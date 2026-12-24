/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Environment
public import Lean.Util.ModuleUsage.Basic
public import Lean.Meta.DiscrTree.Types
import Lean.Util.UsedByChecks
public section

/-!
The indexed extensions of the usage data's `index` questions (C1 row 8, S5a): each extension a reader can read by key
(`Lean.noteTreeKeyed`) registers here its tables and the family that answers for it (`IndexFamily`), which writes an
exported entry's `index` rows and reads a state's answers.
-/

namespace Lean.ModuleUsage

set_option genSizeOf false in
set_option genInjectivity false in
/-- An indexed extension: its registered name, its tries (an `index` question's table: a simp set's or simproc set's
`pre` trie `0`, its `post` trie `1`; the instance table `0`), and the family that answers its `index` questions (`1`
simp sets, `2` simprocs, `3` instances, `4` grind). `classReads`: each reader by key also records the classes it looked
up (`Lean.noteUsageInstance`), so that where its reads by key cannot stand (a question the writer cannot ask, its own
check's miss, a recorder past its bound, code of a library that can see the keyed state) the usage writer leaves the
extension to those reads rather than reading it whole. It adds nothing to the global instance table or the simp set. -/
structure IndexedExtension where
  name : Name
  tries : Array UInt64 := #[0]
  classReads : Bool := false
  family : UInt8 := 0

scoped instance : Inhabited IndexedExtension := ⟨{ name := .anonymous }⟩

/-- The registered indexed extensions, in registration order. Private: code a module runs can only add to it. -/
private builtin_initialize indexedExtensionsRef : IO.Ref (Array IndexedExtension) ← IO.mkRef #[]

/-- Registers `e`; called where its extension is registered. Nothing in stage0, which records no usage: an
interpreted stage build never reads the reference. -/
def registerIndexedExtension (e : IndexedExtension) : IO Unit :=
  unless Internal.isStage0 () do indexedExtensionsRef.modify (·.push e)

/-- The registered indexed extensions by name. A name registered twice maps to `none`, so that no second registration
can describe an extension falsely: the trace writer then reads it whole. -/
def indexedExtensions : BaseIO (Std.HashMap Name (Option IndexedExtension)) := do
  if Internal.isStage0 () then return {}
  return (← indexedExtensionsRef.get).foldl (init := {}) fun m e =>
    m.insert e.name (if m.contains e.name then none else some e)

set_option genSizeOf false in
set_option genInjectivity false in
/-- One `index` row of an exported entry, before the writer digests it (C2 `index`, S5a): the family's row kind, names
and words, and the objects its entry digest and eq digest cover. -/
structure IndexRowDraft where
  kind : UInt8
  names : Array Name := #[]
  words : Array UInt64 := #[]
  target : EnvExtensionEntry
  eq? : Option EnvExtensionEntry := none

set_option genSizeOf false in
set_option genInjectivity false in
/-- What the usage writer needs of a family of indexed extensions for `index` questions (C1 row 8, S5a), registered by
the family's keyed-read module, which reads states raw. A state here is an extension's raw state
(`PersistentEnvExtension.getStateRaw`); a value is a trie value or theorem; an entry is an exported entry. -/
structure IndexFamily where
  id : UInt8
  /-- Table `t` of a state as a discrimination tree, its values as entries; `none` for no such table. -/
  trie? : EnvExtensionState → UInt64 → Option (Lean.Meta.DiscrTree EnvExtensionEntry) := fun _ _ => none
  /-- The object a value's entry digest covers (for a simproc, its `.olean` part). -/
  valueTarget : EnvExtensionEntry → EnvExtensionEntry := fun v => v
  /-- The object a value's eq digest covers (what the family's `BEq` compares), if the family merges values. -/
  valueEq? : EnvExtensionEntry → Option EnvExtensionEntry := fun _ => none
  /-- The name and orientation under which a retrieval reports a value it returned (`Lean.noteTreeReturned`). -/
  valueName : EnvExtensionEntry → Name × Bool := fun _ => (.anonymous, false)
  /-- The rows of an exported entry (`ScopedEnvExtension.Entry`); none for a scoped entry. -/
  rows : EnvExtensionEntry → Array IndexRowDraft := fun _ => #[]
  /-- The answer of a name question in a state, theorems digested by the given function; `none` for a family without
  name facts. -/
  nameFacts? : Option (EnvExtensionState → Name → (EnvExtensionEntry → Digest) → Digest) := none
  /-- The answer of a symbol question in a state, table and symbol, theorems digested by the given function, with the
  origin names of the theorems it holds (the own check's). -/
  symbolFacts? : Option (EnvExtensionState → UInt64 → Name → (EnvExtensionEntry → Digest) → Digest × Array Name) :=
    none
  /-- The names of the values the toolchain's own initializers put in the state (builtin simprocs): left out of the
  answers' value lists and of the own check. -/
  builtinNames : BaseIO (Array Name) := pure #[]
  /-- Whether `n` names a procedure of the state whose code runs where the state is read by key (a simproc): such code
  outside the toolchain makes the family's keyed reads fall back. -/
  runsCode? : Option (EnvExtensionState → Name → Bool) := none
  /-- For a family without tries, whether the state holds a value of that name (grind: a theorem of that origin); the
  own check's test that a returned value is imported. -/
  holds? : Option (EnvExtensionState → Name → Bool) := none

scoped instance : Inhabited IndexFamily := ⟨{ id := 0 }⟩

/-- The registered families, by id. Private: code a module runs can only add to it. -/
private builtin_initialize indexFamiliesRef : IO.Ref (Array IndexFamily) ← IO.mkRef #[]

/-- Registers family `f`; called by the family's keyed-read module. Nothing in stage0. -/
def registerIndexFamily (f : IndexFamily) : IO Unit :=
  unless Internal.isStage0 () do indexFamiliesRef.modify (·.push f)

/-- The family of id `id`, if one registered (the first registration holds). -/
def indexFamily? (id : UInt8) : BaseIO (Option IndexFamily) := do
  return (← indexFamiliesRef.get).find? (·.id == id)

/-- Whether code outside the toolchain registered a callback that runs where an indexed extension is read by key and
can look at its state (`noteLibraryObserver`). -/
private builtin_initialize libraryObserverRef : IO.Ref Bool ← IO.mkRef false

/-- Notes a registration of a callback that can look at the state of an indexed extension where it is read by key (a
grind propagator or solver, `Lean.Meta.Grind.registerBuiltinUpwardPropagator`, `registerSolverExtension`): once the
toolchain's registrations are sealed, it comes from a plugin or a library, and the usage writer reads every keyed
extension whole. -/
def noteLibraryObserver : IO Unit := do
  if (← toolchainSealed) then libraryObserverRef.set true

/-- Whether code outside the toolchain may run where keyed state is read and look at it: it registered such a callback
(`noteLibraryObserver`), or changed a table of builtin callbacks after the seal (`Lean.sealedStateChanged`), for
instance by replacing a builtin simproc's code. -/
def libraryObserver : BaseIO Bool := do
  return (← libraryObserverRef.get) || (← sealedStateChanged)
