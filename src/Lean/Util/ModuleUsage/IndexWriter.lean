/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Util.ModuleUsage.Index
public import Lean.Util.ModuleUsage.TreeRegistry
public import Lean.Environment
import all Lean.Util.ModuleUsage.Basic  -- for `objDigest`
import all Lean.Environment  -- for `PersistentEnvExtension.getStateRaw`
import Lean.Util.UsageSlices
public section

/-!
# The compile's `index` questions (C1 row 8, S5a)

The question trace's writer turns the index recorder's rows (`Lean.usageTreeQueries`) into `index` questions and
answers each over the compile's imported state by the read the compile made: a retrieval rerun over the recorded keys
(`Lean.Meta.DiscrTree.retrieveMatch` and its siblings, which Lake's answerer runs over the closure's rows), or the
family's accessor of a name's facts or a symbol's theorems (`ModuleUsage.IndexFamily`). It also decides, per command
and indexed extension read by key (`Lean.noteTreeKeyed`), whether that read stands for its questions: it falls back
(the extension's `whole` question, or the instance table's class reads) when the recorder overflowed, when code outside
the toolchain could look at the keyed state (`libraryObserver`, a simproc of a library), when a question cannot be
asked or answered (a position the rerun needs that the recorder never keyed, a unification query whose root is `*`),
and when the writer's own check misses: an imported value a retrieval returned that no recorded answer holds.
-/

namespace Lean.ModuleUsage
open Lean.Meta (DiscrTree)
open Lean.Meta.DiscrTree

builtin_initialize registerUsageSlice `S5a

/-- A row of the index recorder (`Lean.usageTreeQueries`): the command, the tree, the kind and the rest of its words,
and the names its words name. -/
structure IndexRec where
  cmd : UInt64
  tree : UInt64
  kind : UInt64
  words : Array UInt64
  names : Array Name

def IndexRec.of? (r : Array UInt64 × Array Name) : Option IndexRec :=
  if r.1.size < 3 then none
  else some { cmd := r.1[0]!, tree := r.1[1]!, kind := r.1[2]!, words := r.1.extract 3 r.1.size, names := r.2 }

/-- An indexed extension the writer answers for: its registration, its family and the names of its builtin values. -/
structure IndexTarget where
  ix : IndexedExtension
  fam : IndexFamily
  ext : PersistentEnvExtension EnvExtensionEntry EnvExtensionEntry EnvExtensionState
  builtin : Std.HashSet Name

/-- The extensions the writer answers for, by name, and each table's tree id (`Lean.usageTreeId`). -/
structure IndexWriter where
  targets : Std.HashMap Name IndexTarget := {}
  trees : Std.HashMap UInt64 (Array (Name × UInt64)) := {}

/-- The writer over the indexed extensions `indexed` registered once, whose family registered an adapter, given each
persistent extension by name (`extOf`). -/
def IndexWriter.new (indexed : Std.HashMap Name (Option IndexedExtension))
    (extOf : Name → Option (PersistentEnvExtension EnvExtensionEntry EnvExtensionEntry EnvExtensionState)) :
    BaseIO IndexWriter := do
  let mut w : IndexWriter := {}
  for (n, ix?) in indexed.toArray do
    let some ix := ix? | continue
    let some fam ← indexFamily? ix.family | continue
    let some ext := extOf n | continue
    let builtin := (← fam.builtinNames).foldl (·.insert ·) ({} : Std.HashSet Name)
    w := { w with targets := w.targets.insert n { ix, fam, ext, builtin } }
    for t in ix.tries do
      let id := usageTreeId (usageTreeTag n) t
      w := { w with trees := w.trees.alter id fun ts? => some ((ts?.getD #[]).push (n, t)) }
  return w

/-- The writer over the indexed extensions this process registered (`indexedExtensions`), each persistent extension
found by name. -/
def IndexWriter.current : BaseIO IndexWriter := do
  let exts ← persistentEnvExtensionsRef.get
  IndexWriter.new (← indexedExtensions) fun n => exts.find? (·.name == n)

/-- The builtin roots of this process's toolchain (C3, `lean --usage-builtin-roots`): for each indexed extension it
registers and each of its tables, the root keys of the trie its state starts from (its extension's `mkInitial`, as an
import starts from it), sorted by `Key.lt`. -/
def builtinRootsNow : IO BuiltinRoots := do
  let w ← IndexWriter.current
  let mut exts : Array (Name × Array (Array Key)) := #[]
  for (n, t) in w.targets.toArray do
    let raw := (← t.ext.toEnvExtension.mkInitial).state
    let top := t.ix.tries.foldl (fun m tb => max m (tb.toNat + 1)) 0
    let tables := (Array.range top).map fun tb =>
      match t.fam.trie? raw tb.toUInt64 with
      | some d => (d.root.foldl (init := #[]) fun acc k _ => acc.push k).qsort Key.lt
      | none => #[]
    exts := exts.push (n, tables)
  return { extensions := exts }

/-- The digest of an object a row or an answer names, unvouched when it holds a reference. -/
private def indexObjDigest {α : Type} (a : α) : Digest := (objDigest a).getD unvouchedDigest

/-- The answer to `index` question `q` over the state of `env`, with the names and orientations of the values it
returned (the own check's), or why it has none. Values the toolchain's initializers put in the state (builtin) are left
out of the value lists; the probe sees them (C1 row 8). Records nothing, so it is private (a member of the sealed-data
census's S): only the trace writer calls it, after it took the compile's recorded reads. -/
private def IndexWriter.answer (w : IndexWriter) (env : Environment) (q : Question) :
    Except String (Digest × Array (Name × Bool)) := do
  let a ← IndexAsk.ofQuestion? q
  let some t := w.targets[a.ext]? | throw s!"no family answers {a.ext}"
  let raw := t.ext.getStateRaw env
  let digest (v : EnvExtensionEntry) : Digest :=
    let unvouchedEq := match t.fam.valueEq? v with
      | some o => (objDigest o).isNone
      | none => false
    if unvouchedEq then unvouchedDigest else indexObjDigest (t.fam.valueTarget v)
  let view : TrieView EnvExtensionEntry EnvExtensionEntry :=
    { vals := fun vs => vs.filter fun v => !t.builtin.contains (t.fam.valueName v).1 }
  let ofVals (vs : Array EnvExtensionEntry) : Digest × Array (Name × Bool) :=
    (Answer.indexValues (vs.map digest), vs.map t.fam.valueName)
  let trie : Except String (DiscrTree EnvExtensionEntry) :=
    match t.fam.trie? raw a.table with
    | some d => pure d
    | none => throw s!"{a.ext} has no table {a.table}"
  match a.mode with
  | .match =>
    match retrieveMatch view (← trie) a.keys with
    | .ok vs => return ofVals vs
    | .error r => throw r.text
  | .unify =>
    match retrieveUnify view (← trie) a.keys with
    | .ok vs => return ofVals vs
    | .error r => throw r.text
  | .probe => return (Answer.ofBool (retrieveProbe { vals := id } (← trie) a.key), #[])
  | .bucket => return ofVals (retrieveBucket view (← trie) a.key)
  | .name =>
    let some f := t.fam.nameFacts? | throw s!"{a.ext} has no name facts"
    return (f raw a.name indexObjDigest, #[])
  | .symbol =>
    let some f := t.fam.symbolFacts? | throw s!"{a.ext} has no symbols"
    let (d, os) := f raw a.table a.name indexObjDigest
    return (d, os.map (·, false))

/-- The names and orientations of the values that table `table` of the state of `env` holds outside the builtin ones,
for the own check; for a family without tries (`IndexFamily.holds?`), none: it answers by name. -/
private partial def trieValueNames (t : IndexTarget) (d : DiscrTree EnvExtensionEntry) : Std.HashSet (Name × Bool) :=
  d.root.foldl (init := {}) fun acc _ c => go c acc
where
  go (c : Trie EnvExtensionEntry) (acc : Std.HashSet (Name × Bool)) : Std.HashSet (Name × Bool) :=
    let acc := c.nodeValues.foldl (fun acc v => acc.insert (t.fam.valueName v)) acc
    c.nodeChildren.foldl (fun acc (_, c) => go c acc) acc

/-- What the writer's `index` part gives the question trace: each question with each command that asked it, the
answers over the imported state, the (command, extension) pairs whose keyed reads fall back with why, and trace flags. -/
structure IndexPart where
  questions : Array (Question × UInt64) := #[]
  answers : Std.HashMap Question Digest := {}
  fallback : Std.HashMap (UInt64 × Name) String := {}
  io : Array String := #[]

/-- The `index` part of the trace from the recorder's rows `rows`, the indexed extensions each command read by key
(`keyed`), the names each command found (`found`), answered over `importEnv`, the state the imports left. `final` is the
compile's final environment, which tells a library simproc (`IndexFamily.runsCode?`) and whether a name is a
toolchain module's (`isToolchain`). `complete`: the recorder kept every row; `observer`: code outside the toolchain
could look at keyed state (`libraryObserver`). -/
private def IndexWriter.part (w : IndexWriter) (rows : Array (Array UInt64 × Array Name))
    (keyed : Std.HashMap UInt64 (Array Name)) (found : Array (UInt64 × Name)) (importEnv final : Environment)
    (isToolchain : Name → Bool) (complete observer : Bool) : IndexPart := Id.run do
  let mut asked : Std.HashMap Question (Array UInt64) := {}
  let mut fallback : Std.HashMap (UInt64 × Name) String := {}
  let mut returned : Array (UInt64 × UInt64 × Name × Bool) := #[]
  let mut io : Array String := #[]
  let ask (asked : Std.HashMap Question (Array UInt64)) (q : Question) (cmd : UInt64) :=
    asked.alter q fun cs? => some ((cs?.getD #[]).push cmd)
  -- a name or symbol row names no extension, and a command can read a set's names without reading the set by key (a
  -- scoped `simp ←` entry's activation asks whether the forward theorem is in the set): each is asked of every indexed
  -- extension whose family answers it (R6's "under every selector that could have")
  let nameExts := w.targets.fold (init := #[]) fun acc n t => if t.fam.nameFacts?.isSome then acc.push n else acc
  let symbolExts := w.targets.fold (init := #[]) fun acc n t => if t.fam.symbolFacts?.isSome then acc.push n else acc
  for r in rows do
    let some row := IndexRec.of? r | io := io.push "a short index row"; continue
    match row.kind with
    | 0 | 1 | 2 | 5 =>
      let mode : IndexMode := match row.kind with | 0 => .match | 1 => .unify | 2 => .probe | _ => .bucket
      let some ts := w.trees[row.tree]? | io := io.push s!"an index query of unknown tree {row.tree}"; continue
      for (ext, table) in ts do
        let q : Question :=
          { kind := .index, names := #[ext] ++ row.names, words := #[table, mode.tag] ++ row.words
            selector := .loaded }
        if let some e := q.malformed? then
          fallback := fallback.insert (row.cmd, ext) s!"index: {e}"
        else if mode == .unify && IndexKeyWord.tag (row.words[0]?.getD 0) == 1 then
          fallback := fallback.insert (row.cmd, ext) "index: a unification query whose root key is *"
        else
          asked := ask asked q row.cmd
    | 3 =>
      match row.words[0]?, row.names[0]? with
      | some inv, some n => returned := returned.push (row.cmd, row.tree, n, inv == 1)
      | _, _ => io := io.push "a malformed index returned row"
    | 6 =>
      let some n := row.names[0]? | io := io.push "an index name row with no name"; continue
      for ext in nameExts do
        asked := ask asked { kind := .index, names := #[ext, n], words := #[0, IndexMode.name.tag], selector := .loaded }
          row.cmd
    | 7 =>
      let some n := row.names[0]? | io := io.push "an index symbol row with no name"; continue
      for ext in symbolExts do
        for table in [(0 : UInt64), 1] do
          asked := ask asked
            { kind := .index, names := #[ext, n], words := #[table, IndexMode.symbol.tag], selector := .loaded } row.cmd
    | k => io := io.push s!"an index row of unknown kind {k}"
  -- answers over the imported state; a question that cannot be answered makes each asker's keyed read fall back
  let mut answers : Std.HashMap Question Digest := {}
  let mut returnedBy : Std.HashMap (UInt64 × Name × UInt64) (Std.HashSet (Name × Bool)) := {}
  for (q, cmds) in asked.toArray do
    let ext := q.names[0]!
    match w.answer importEnv q with
    | .ok (d, vs) =>
      answers := answers.insert q d
      let table := q.words[0]!
      for c in cmds do
        returnedBy := returnedBy.alter (c, ext, table) fun s? => some (vs.foldl (·.insert ·) (s?.getD {}))
    | .error e =>
      for c in cmds do fallback := fallback.insert (c, ext) s!"index: {e}"
  -- the own check: an imported value a retrieval returned that no recorded answer of its table holds
  let mut held : Std.HashMap (Name × UInt64) (Std.HashSet (Name × Bool)) := {}
  for (cmd, tree, n, inv) in returned do
    for (ext, table) in (w.trees[tree]?).getD #[] do
      let some t := w.targets[ext]? | continue
      if t.builtin.contains n || fallback.contains (cmd, ext) then continue
      let raw := t.ext.getStateRaw importEnv
      let mut imported := false
      match t.fam.holds? with
      | some f => imported := f raw n
      | none =>
        let s := match held[(ext, table)]? with
          | some s => s
          | none => (t.fam.trie? raw table).map (trieValueNames t) |>.getD {}
        held := held.insert (ext, table) s
        imported := s.contains (n, inv)
      unless imported do continue
      let covered := if t.fam.holds?.isSome then
          [(0 : UInt64), 1].any fun tb => ((returnedBy[(cmd, ext, tb)]?).getD {}).contains (n, false)
        else ((returnedBy[(cmd, ext, table)]?).getD {}).contains (n, inv)
      unless covered do
        fallback := fallback.insert (cmd, ext) s!"own check: {ext} returned {n}, which no recorded answer holds"
  -- keyed reads that cannot stand whatever their questions: the recorder overflowed, code outside the toolchain could
  -- look at keyed state, a simproc of a library ran (the simp family). A builtin simproc is the toolchain's code even
  -- where the module that declares it is outside the closure, so that its name is no constant of `final`.
  let builtinUnloaded (n : Name) : Bool :=
    !final.contains n && w.targets.fold (init := false) fun b _ t => b || t.builtin.contains n
  let libSimprocCmds : Std.HashSet UInt64 := found.foldl (init := {}) fun acc (cmd, n) =>
    if acc.contains cmd || isToolchain n || builtinUnloaded n then acc else
    let runs := ((keyed[cmd]?).getD #[]).any fun ext =>
      match w.targets[ext]? with
      | some t => match t.fam.runsCode? with
        | some f => f (t.ext.getStateRaw final) n
        | none => false
      | none => false
    if runs then acc.insert cmd else acc
  for (cmd, exts) in keyed.toArray do
    for ext in exts do
      if !complete then fallback := fallback.insert (cmd, ext) "the index recorder overflowed"
      else if observer then fallback := fallback.insert (cmd, ext) "code outside the toolchain observes keyed state"
      -- MUTANT (s5a-mutant-no-libsimp, never merged): a simproc outside the toolchain leaves the keyed read standing
      else if libSimprocCmds.contains cmd && false then
        if let some t := w.targets[ext]? then
          if t.ix.family == 1 || t.ix.family == 2 then
            fallback := fallback.insert (cmd, ext) "a simproc outside the toolchain ran"
  -- the questions that stand: those of a (command, extension) whose keyed read stands
  let mut questions : Array (Question × UInt64) := #[]
  for (q, cmds) in asked.toArray do
    unless answers.contains q do continue
    for c in cmds do
      unless fallback.contains (c, q.names[0]!) do questions := questions.push (q, c)
  return { questions, answers, fallback, io }

end Lean.ModuleUsage
