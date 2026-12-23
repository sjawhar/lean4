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

set_option genSizeOf false in
set_option genInjectivity false in
/-- What the usage writer's self-check (`treeSelfCheck`) leaves of the extensions a reader read by key. -/
structure TreeSelfCheck where
  /-- The misses (`TreeUncovered`), sorted by extension, trie and module. -/
  uncovered : Array TreeUncovered
  /-- The extensions still read by key: those with no miss. -/
  keyed : Array IndexedExtension
  /-- The extensions read whole: the reader's whole reads, then each extension with a miss, unless its readers also
  recorded the classes they looked up (`IndexedExtension.classReads`), which then stand for it. -/
  states : Array Name
  /-- The `treeWhole` rows of the extensions read whole for a miss, each with `WholeCause.selfCheckMiss`. -/
  whole : Array (Name × WholeCause)

/-- The usage writer's self-check of the rule `rule` (the writer passes `treeSelectedByQueries`): for each trie of an
extension read by key (`sets`: the extension, the trie, its recorded queries and the hashes of the names of the entries
its retrievals returned, `TreeQuerySet.ofRecorded`), the closure's modules (`imported`) with a returned entry that the
rule selects for none of the queries `queries` (`treeUncovered`). An extension of `keyed₀`, those read by key, with a miss
is read whole, as the reader's whole reads `states₀` are, and named with `WholeCause.selfCheckMiss`. Under the check's
removal control (`treeLayerOffTest 2`) it finds no miss. -/
def treeSelfCheck (rule : TreeQueryIndex → TreeKind → TreeEntry → Bool)
    (sets : Array (IndexedExtension × UInt64 × TreeQuerySet × Array UInt64)) (queries : TreeQueries)
    (imported : Array (Name × ImportReadDigests)) (keyed₀ : Array IndexedExtension) (states₀ : Array Name) :
    TreeSelfCheck := Id.run do
  let mut uncovered : Array TreeUncovered := #[]
  for (ix, trie, (_, returned)) in (if treeLayerOffTest 2 then #[] else sets) do
    for m in treeUncovered rule (queries.indexFor ix.name) ix.name ix.kind trie imported returned do
      uncovered := uncovered.push { rule := ix.kind.key.name, module := m, ext := ix.name, trie }
  let (keyed, states) := keyed₀.foldl (init := ((#[] : Array IndexedExtension), states₀)) fun (ks, ss) ix =>
    if uncovered.any (·.ext == ix.name) then (ks, if ix.classReads then ss else ss.push ix.name) else (ks.push ix, ss)
  return {
    uncovered := uncovered.qsort fun a b => Name.quickLt a.ext b.ext || (a.ext == b.ext &&
      (a.trie < b.trie || (a.trie == b.trie && Name.quickLt a.module b.module)))
    keyed, states
    whole := (states.filter fun e => uncovered.any (·.ext == e)).map (·, WholeCause.selfCheckMiss) }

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
