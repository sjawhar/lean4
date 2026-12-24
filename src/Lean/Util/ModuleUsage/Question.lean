/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Util.ModuleUsage.Basic
public import Std.Data.HashMap.Basic
public section

/-!
The questions a compile asks of its imports (`doc/dev/usage-trace.md`, C1), shared by the trace writer and Lake's
answerer. A question is a kind, a key and, for `const`, a field; its answer is a `Digest`, `Digest.absent` when there
is no such thing.
-/

namespace Lean.ModuleUsage

/-- The kind of a question. Each kind's tag (`QKind.tag`) is its number in C1's table, and it is what the records
write, so a tag never changes meaning. -/
inductive QKind where
  | const | resolve | ns | entry | scope | modEntries | header | index | inst | code | spec | whole | allConsts
  | allResolved | tables | inits | extra | closureLoads | module | modules | moduleIdx | moduleOrder | toolchainInfo
  deriving BEq, Hashable, Inhabited, Repr

/-- Every kind, in tag order. -/
def QKind.all : Array QKind := #[.const, .resolve, .ns, .entry, .scope, .modEntries, .header, .index, .inst, .code,
  .spec, .whole, .allConsts, .allResolved, .tables, .inits, .extra, .closureLoads, .module, .modules, .moduleIdx,
  .moduleOrder, .toolchainInfo]

def QKind.tag : QKind → UInt8
  | .const => 1 | .resolve => 2 | .ns => 3 | .entry => 4 | .scope => 5 | .modEntries => 6 | .header => 7
  | .index => 8 | .inst => 9 | .code => 10 | .spec => 11 | .whole => 12 | .allConsts => 13 | .allResolved => 14
  | .tables => 15 | .inits => 16 | .extra => 17 | .closureLoads => 18 | .module => 19 | .modules => 20
  | .moduleIdx => 21 | .moduleOrder => 22 | .toolchainInfo => 23

def QKind.ofTag? (t : UInt8) : Option QKind :=
  if 1 ≤ t && t ≤ 23 then QKind.all[(t - 1).toNat]? else none

/-- The name C1 gives the kind, as `lake explain` prints it. -/
def QKind.label : QKind → String
  | .const => "const" | .resolve => "resolve" | .ns => "ns" | .entry => "entry" | .scope => "scope"
  | .modEntries => "modEntries" | .header => "header" | .index => "index" | .inst => "inst" | .code => "code"
  | .spec => "spec" | .whole => "whole" | .allConsts => "allConsts" | .allResolved => "allResolved"
  | .tables => "tables" | .inits => "inits" | .extra => "extra" | .closureLoads => "closureLoads"
  | .module => "module" | .modules => "modules" | .moduleIdx => "moduleIdx" | .moduleOrder => "moduleOrder"
  | .toolchainInfo => "toolchainInfo"

/-- How many names a key of this kind holds. Only `index` (any number) and `spec` (two) keys also hold words. -/
def QKind.keyNames : QKind → Nat
  | .const | .resolve | .ns | .header | .index | .inst | .code | .whole | .extra | .module | .moduleIdx => 1
  | .entry | .scope | .modEntries | .moduleOrder => 2
  | .spec | .allConsts | .allResolved | .tables | .inits | .closureLoads | .modules | .toolchainInfo => 0

/-- What of a constant a `const` question asks; every other kind asks `none`. -/
inductive Field where
  | none | semantic | exact | value | sig
  deriving BEq, Hashable, Inhabited, Repr

def Field.tag : Field → UInt8
  | .none => 0 | .semantic => 1 | .exact => 2 | .value => 3 | .sig => 4

def Field.ofTag? : UInt8 → Option Field
  | 0 => some .none | 1 => some .semantic | 2 => some .exact | 3 => some .value | 4 => some .sig | _ => none

def Field.label : Field → String
  | .none => "" | .semantic => "semantic" | .exact => "exact" | .value => "value" | .sig => "sig"

/-- How a module of the closure is loaded, as its import artifacts say (C1 row 19): a file outside the module system
(`plain`), a `module` file at its exported level, with its private data (`import all`), or with its server data. -/
inductive LoadLevel where
  | plain | exported | «private» | server
  deriving BEq, Hashable, Inhabited, Repr

def LoadLevel.tag : LoadLevel → UInt8
  | .plain => 0 | .exported => 1 | .private => 2 | .server => 3

def LoadLevel.ofTag? : UInt8 → Option LoadLevel
  | 0 => some .plain | 1 => some .exported | 2 => some .private | 3 => some .server | _ => none

/-- A question: what was asked of the imports. `names` and `words` are the key, as `QKind.keyNames` says: an
`index` key is its extension and the query's words (tree, kind, key codes), a `spec` key is the specialization key's
digest as two words (`hi`, `lo`). A `moduleOrder` key names two distinct modules in `Name.quickLt` order. -/
structure Question where
  kind : QKind
  names : Array Name := #[]
  words : Array UInt64 := #[]
  field : Field := .none
  deriving BEq, Hashable, Inhabited, Repr

/-- `a` and `b` element by element, a proper prefix first. -/
@[specialize] def cmpArrays {α : Type} [Inhabited α] (cmp : α → α → Ordering) (a b : Array α) : Ordering := Id.run do
  for i in [0:min a.size b.size] do
    match cmp a[i]! b[i]! with
    | .eq => pure ()
    | o => return o
  return compare a.size b.size

/-- The canonical order of questions, the order of a trace's question table (C2): by kind tag, then the key's names
by `Name.quickCmp` (the order of their ids in the name table), then the key's words, then the field. -/
def Question.cmp (a b : Question) : Ordering :=
  (compare a.kind.tag b.kind.tag).then <| (cmpArrays Name.quickCmp a.names b.names).then <|
    (cmpArrays compare a.words b.words).then (compare a.field.tag b.field.tag)

instance : Ord Question := ⟨Question.cmp⟩

/-- The question as `lake explain` names it: its kind, its key's names and words, and a `const` question's field,
such as `resolve Demo.helper` or `const Nat.add exact`. -/
def Question.render (q : Question) : String :=
  let s := q.names.foldl (fun s n => s ++ " " ++ n.toString) q.kind.label
  let s := q.words.foldl (fun s w => s ++ " " ++ toString w) s
  if q.field == .none then s else s ++ " " ++ q.field.label

instance : ToString Question := ⟨Question.render⟩

/-- Why `q` is no question C1 allows, if it is not: its key's shape, or a field on a kind other than `const`. -/
def Question.malformed? (q : Question) : Option String :=
  if q.names.size != q.kind.keyNames then
    some s!"a {q.kind.label} question has {q.names.size} names, not {q.kind.keyNames}"
  else if q.kind == .spec && q.words.size != 2 then
    some s!"a spec question has {q.words.size} words, not 2"
  else if q.kind != .index && q.kind != .spec && !q.words.isEmpty then
    some s!"a {q.kind.label} question has words"
  else if q.kind == .const && q.field == .none then
    some "a const question has no field"
  else if q.kind != .const && q.field != .none then
    some s!"a {q.kind.label} question has field {q.field.label}"
  else if q.kind == .moduleOrder && !Name.quickLt q.names[0]! q.names[1]! then
    some "a moduleOrder question's modules are not two in Name.quickLt order"
  else none

/-- The largest record a reader decodes: 256 MiB. -/
def maxRecordSize : Nat := 256 * 1024 * 1024

/-- The names of a record's name table, from all the names it refers to: each once, in `Name.quickLt` order, so that
ids compare as their names do. -/
def nameTableOf (names : Array Name) : Array Name :=
  (names.qsort Name.quickLt).foldl (init := #[]) fun acc n => if acc.back? == some n then acc else acc.push n

/-- The id of each name of `table` (from `nameTableOf`). -/
def nameIds (table : Array Name) : Std.HashMap Name Nat :=
  table.zipIdx.foldl (init := Std.HashMap.emptyWithCapacity table.size) fun m (n, i) => m.insert n i

/-- A name table: its size, then each name (`Enc.name`). -/
def Enc.nameTable (e : Enc) (table : Array Name) : Enc := e.varray table Enc.name

/-- A name table as `Enc.nameTable` writes it, refusing two equal names and names out of `Name.quickLt` order. -/
def Dec.nameTable : Dec (Array Name) := do
  let n ← Dec.uvar
  let mut table := Array.emptyWithCapacity (min n 65536)
  for _ in [0:n] do
    let m ← Dec.name
    if let some p := table.back? then
      if p == m then throw s!"the name {m} is in the name table twice"
      unless Name.quickLt p m do throw "the name table is not in Name.quickLt order"
    table := table.push m
  return table

/-- A name id (`Enc.uvar`), which must be below `size`, the name table's size. -/
def Dec.nameId (size : Nat) : Dec Nat := do
  let i ← Dec.uvar
  unless i < size do throw s!"name id {i} is not in the name table"
  return i

/-- Fails unless `table` holds exactly the names of `used`, each of which it holds: a name table holds no name its
record does not use. -/
def checkNamesUsed (table used : Array Name) : Dec Unit := do
  unless (nameTableOf used).size == table.size do throw "the name table holds a name the record does not use"

/-- Words as `Enc.varray` of `Enc.u64` writes them. -/
def Dec.words : Dec (Array UInt64) := do
  let n ← Dec.uvar
  unless 8 * n ≤ (← read).size do throw "truncated"
  let mut ws := Array.emptyWithCapacity n
  for _ in [0:n] do ws := ws.push (← Dec.u64)
  return ws

/-- `Enc.opt` of `Enc.digest`. -/
def Dec.optDigest : Dec (Option Digest) := do
  match ← Dec.u8 with
  | 0 => return none
  | 1 => return some (← Dec.digest)
  | t => throw s!"unknown option tag {t}"

/-- A question's key and field after its kind tag: the key's names (`Enc.uvar` count, then ids), its words
(`Enc.uvar` count, then `Enc.u64` each), and the field tag. -/
def Enc.questionKey (e : Enc) (ids : Std.HashMap Name Nat) (q : Question) : Enc :=
  (q.names.foldl (fun e n => e.uvar ids[n]!) (e.uvar q.names.size) |>.varray q.words Enc.u64).u8 q.field.tag

/-- A question as `Enc.u8` of its kind tag and `Enc.questionKey` wrote it, with its names as ids into a name table of
`size` names. The caller checks the rest of what C1 allows (`Question.malformed?`) once the names are known. -/
def Dec.questionIds (size : Nat) : Dec (QKind × Array Nat × Array UInt64 × Field) := do
  let t ← Dec.u8
  let some kind := QKind.ofTag? t | throw s!"unknown question kind {t}"
  let n ← Dec.uvar
  unless n == kind.keyNames do throw s!"a {kind.label} question has {n} names, not {kind.keyNames}"
  let mut names := #[]
  for _ in [0:n] do names := names.push (← Dec.nameId size)
  let words ← Dec.words
  let f ← Dec.u8
  let some field := Field.ofTag? f | throw s!"unknown field {f}"
  return (kind, names, words, field)

end Lean.ModuleUsage
