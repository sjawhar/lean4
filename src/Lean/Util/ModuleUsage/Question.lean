/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Util.ModuleUsage.Basic
public import Lean.Setup
public import Std.Data.HashMap.Basic
public section

/-!
The questions a compile asks of its imports (`doc/dev/usage-trace.md`, C1), shared by the trace writer and Lake's
answerer. A question is a kind, a key and, for `const` and `modulesUnder`, a field; its answer is a `Digest`,
`Digest.absent` when there is no such thing.
-/

namespace Lean.ModuleUsage

/-- The kind of a question. Each kind's tag (`QKind.tag`) is its number in C1's table, and it is what the records
write, so a tag never changes meaning. -/
inductive QKind where
  | const | resolve | ns | entry | scope | modEntries | header | index | inst | code | spec | whole | allConsts
  | allResolved | tables | inits | extra | closureLoads | module | modules | moduleIdx | moduleOrder | toolchainInfo
  | modulesUnder
  deriving BEq, Hashable, Inhabited, Repr

/-- Every kind, in tag order. -/
def QKind.all : Array QKind := #[.const, .resolve, .ns, .entry, .scope, .modEntries, .header, .index, .inst, .code,
  .spec, .whole, .allConsts, .allResolved, .tables, .inits, .extra, .closureLoads, .module, .modules, .moduleIdx,
  .moduleOrder, .toolchainInfo, .modulesUnder]

def QKind.tag : QKind → UInt8
  | .const => 1 | .resolve => 2 | .ns => 3 | .entry => 4 | .scope => 5 | .modEntries => 6 | .header => 7
  | .index => 8 | .inst => 9 | .code => 10 | .spec => 11 | .whole => 12 | .allConsts => 13 | .allResolved => 14
  | .tables => 15 | .inits => 16 | .extra => 17 | .closureLoads => 18 | .module => 19 | .modules => 20
  | .moduleIdx => 21 | .moduleOrder => 22 | .toolchainInfo => 23 | .modulesUnder => 24

def QKind.ofTag? (t : UInt8) : Option QKind :=
  if 1 ≤ t && t ≤ 24 then QKind.all[(t - 1).toNat]? else none

/-- The name C1 gives the kind, as `lake explain` prints it. -/
def QKind.label : QKind → String
  | .const => "const" | .resolve => "resolve" | .ns => "ns" | .entry => "entry" | .scope => "scope"
  | .modEntries => "modEntries" | .header => "header" | .index => "index" | .inst => "inst" | .code => "code"
  | .spec => "spec" | .whole => "whole" | .allConsts => "allConsts" | .allResolved => "allResolved"
  | .tables => "tables" | .inits => "inits" | .extra => "extra" | .closureLoads => "closureLoads"
  | .module => "module" | .modules => "modules" | .moduleIdx => "moduleIdx" | .moduleOrder => "moduleOrder"
  | .toolchainInfo => "toolchainInfo" | .modulesUnder => "modulesUnder"

/-- How many names a key of this kind holds. Only `index` (any number) and `spec` (two) keys also hold words. -/
def QKind.keyNames : QKind → Nat
  | .const | .resolve | .ns | .header | .index | .inst | .code | .whole | .extra | .module | .moduleIdx
  | .modulesUnder => 1
  | .entry | .scope | .modEntries | .moduleOrder => 2
  | .spec | .allConsts | .allResolved | .tables | .inits | .closureLoads | .modules | .toolchainInfo => 0

/-- What a `const` question asks of a constant (`semantic`, `exact`, `value`, `sig`), or a `modulesUnder` question of
the closure modules under its prefix (`anyRuntimeIR`, `list`); every other kind asks `none`. -/
inductive Field where
  | none | semantic | exact | value | sig | anyRuntimeIR | list
  deriving BEq, Hashable, Inhabited, Repr

def Field.tag : Field → UInt8
  | .none => 0 | .semantic => 1 | .exact => 2 | .value => 3 | .sig => 4 | .anyRuntimeIR => 5 | .list => 6

def Field.ofTag? : UInt8 → Option Field
  | 0 => some .none | 1 => some .semantic | 2 => some .exact | 3 => some .value | 4 => some .sig
  | 5 => some .anyRuntimeIR | 6 => some .list | _ => none

def Field.label : Field → String
  | .none => "" | .semantic => "semantic" | .exact => "exact" | .value => "value" | .sig => "sig"
  | .anyRuntimeIR => "anyRuntimeIR" | .list => "list"

/-- The fields a question of kind `k` may ask. -/
def QKind.fields : QKind → Array Field
  | .const => #[.semantic, .exact, .value, .sig]
  | .modulesUnder => #[.anyRuntimeIR, .list]
  | _ => #[.none]

/-- Which parts of a closure module's `.olean` an importer loads, as its import artifacts say: a file outside the
module system (`plain`), a `module` file at its exported level, with its server data, or with its private data
(`import all`). Each `module` level holds the ones before it in `exported`, `server`, `private`. -/
inductive LoadLevel where
  | plain | exported | «private» | server
  deriving BEq, Hashable, Inhabited, Repr

def LoadLevel.tag : LoadLevel → UInt8
  | .plain => 0 | .exported => 1 | .private => 2 | .server => 3

def LoadLevel.ofTag? : UInt8 → Option LoadLevel
  | 0 => some .plain | 1 => some .exported | 2 => some .private | 3 => some .server | _ => none

/-- The order in which `module` levels hold each other: `exported`, then `server`, then `private`. -/
def LoadLevel.rank : LoadLevel → Nat
  | .plain => 0 | .exported => 1 | .server => 2 | .private => 3

/-- Whether an importer that loads a module at level `load` sees what the module's record holds at level `row`. -/
def LoadLevel.sees (load row : LoadLevel) : Bool :=
  if load == .plain || row == .plain then load == row else row.rank ≤ load.rank

/-- What a namespace question answers when the namespace exists (C1 row 3). -/
inductive NsVisibility where
  | «private» | «public»
  deriving BEq, Hashable, Inhabited, Repr

def NsVisibility.tag : NsVisibility → UInt8
  | .private => 1 | .public => 2

def NsVisibility.ofTag? : UInt8 → Option NsVisibility
  | 1 => some .private | 2 => some .public | _ => none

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

/-- The question as `lake explain` names it: its kind, its key's names and words, and its field, such as
`resolve Demo.helper` or `const Nat.add exact`. -/
def Question.render (q : Question) : String :=
  let s := q.names.foldl (fun s n => s ++ " " ++ n.toString) q.kind.label
  let s := q.words.foldl (fun s w => s ++ " " ++ toString w) s
  if q.field == .none then s else s ++ " " ++ q.field.label

instance : ToString Question := ⟨Question.render⟩

/-- Why `q` is no question C1 allows, if it is not: its key's shape, or a field its kind does not ask. -/
def Question.malformed? (q : Question) : Option String :=
  if q.names.size != q.kind.keyNames then
    some s!"a {q.kind.label} question has {q.names.size} names, not {q.kind.keyNames}"
  else if q.kind == .spec && q.words.size != 2 then
    some s!"a spec question has {q.words.size} words, not 2"
  else if q.kind != .index && q.kind != .spec && !q.words.isEmpty then
    some s!"a {q.kind.label} question has words"
  else if !q.kind.fields.contains q.field then
    some s!"a {q.kind.label} question has field {if q.field == .none then "none" else q.field.label}"
  else if q.kind == .moduleOrder && !Name.quickLt q.names[0]! q.names[1]! then
    some "a moduleOrder question's modules are not two in Name.quickLt order"
  else none

/-- How the closure holds one module (C1 rows 19, 20 and 24): Lean's `EffectiveImport` of it, which the compile reads
from its environment and Lake simulates from the modules' records. -/
structure ClosureEntry where
  module : Name
  importAll : Bool
  isExported : Bool
  isMeta : Bool
  irPhases : IRPhases
  hasData : Bool
  hasIR : Bool
  deriving BEq, Inhabited, Repr

def irPhasesTag : IRPhases → UInt8
  | .runtime => 0 | .comptime => 1 | .all => 2

/-! The answers of C1, one definition each, which the compile's writer and Lake's answerer both compute. Every answer
other than `Digest.absent` is the digest of an `Enc` that starts with its kind's tag, so that answers of different
kinds never coincide. -/
namespace Answer

@[inline] def tagged (tag : String) (f : Enc → Enc) : Digest := (f (({} : Enc).str tag)).finish

/-- A Boolean answer: `Digest.absent` for `false` (nothing qualifies, R1). -/
def ofBool (b : Bool) : Digest := if b then tagged "true" id else .absent

/-- The visibility of a namespace (C1 row 3). -/
def visibility : NsVisibility → Digest
  | .private => tagged "ns.private" id
  | .public => tagged "ns.public" id

/-- The provider of a name and the kinds under which it provides it (C1 row 2). -/
def resolve (module : Name) (kinds : UInt8) : Digest := tagged "resolve" (·.name module |>.u8 kinds)

/-- A module's position in the import order (C1 row 21). -/
def moduleIdx (i : Nat) : Digest := tagged "moduleIdx" (·.uvar i)

/-- Whether the first module of a `moduleOrder` key comes first (C1 row 22). -/
def moduleOrder (firstFirst : Bool) : Digest := tagged "moduleOrder" (·.bool firstFirst)

/-- The githash of the toolchain (C1 row 23). -/
def toolchainInfo (githash : String) : Digest := tagged "toolchainInfo" (·.str githash)

/-- One closure module's whole `EffectiveImport` (C1 row 19). -/
def closureEntry (e : ClosureEntry) : Digest :=
  tagged "module" fun x => x.name e.module |>.bool e.importAll |>.bool e.isExported |>.bool e.isMeta
    |>.u8 (irPhasesTag e.irPhases) |>.bool e.hasData |>.bool e.hasIR

/-- An ordered answer (R3): the contributors with an item under the key, each with its item, in the importer's
import order; `Digest.absent` when there is none (R1, R2), so a module that joins or leaves with no item changes
nothing. -/
def ordered (rows : Array (Name × Digest)) : Digest :=
  if rows.isEmpty then .absent else tagged "ordered" (·.varray rows fun e (m, d) => e.name m |>.digest d)

/-- The answer of the first contributor in import order, the one Lean's environment uses when several declare one
name (`mergeModuleTreesLazy` keeps the first); `Digest.absent` when there is none. -/
def first (rows : Array (Name × Digest)) : Digest := rows[0]?.elim .absent (·.2)

/-- C1 row 18: per kernel name that two or more closure modules declare, every declarer with its exact digest, in
import order; the names in `Name.quickLt` order; `Digest.absent` when no name has two declarers. -/
def closureLoads (dups : Array (Name × Array (Name × Digest))) : Digest :=
  if dups.isEmpty then .absent else
    tagged "closureLoads" (·.varray dups fun e (n, ds) => e.name n |>.varray ds fun e (m, d) => e.name m |>.digest d)

/-- C1 row 18's answer from `declarations`: each kernel constant a closure module declares, as (name, module, its
`const exact` digest), the modules in import order (a module declares a name when the row an importer sees of it,
`visibleRows`, has the kernel kind bit). Keeps the names two or more modules declare. -/
def closureLoadsOf (declarations : Array (Name × Name × Digest)) : Digest := Id.run do
  let mut byName : Std.HashMap Name (Array (Name × Digest)) := {}
  for (n, m, d) in declarations do
    byName := byName.alter n fun ds? => some ((ds?.getD #[]).push (m, d))
  let dups := byName.toArray.filter (·.2.size ≥ 2) |>.qsort fun a b => Name.quickLt a.1 b.1
  return closureLoads dups

/-- The visibility a namespace question answers from its contributors' items: `public` if any module makes it public,
else `private` if any declares it, else absent. -/
def strongestVisibility (rows : Array (Name × Digest)) : Digest :=
  if rows.any (·.2 == visibility .public) then visibility .public
  else if rows.any (·.2 == visibility .private) then visibility .private
  else .absent

end Answer

/-- Whether questions of this kind are answered from the items the closure modules contribute (`Question.combine`),
rather than from the closure itself (`Question.closureAnswer`). -/
def QKind.fromItems : QKind → Bool
  | .closureLoads | .module | .modules | .moduleIdx | .moduleOrder | .toolchainInfo | .modulesUnder => false
  | _ => true

/-- The answer to `q`, a question of a kind answered from items (`QKind.fromItems`), given `rows`: each closure module
with an item under `q`'s key, with that item, in the importer's import order, toolchain modules included. -/
def Question.combine (q : Question) (rows : Array (Name × Digest)) : Digest :=
  match q.kind with
  | .const | .resolve | .code | .modEntries | .header | .extra => Answer.first rows
  | .ns => Answer.strongestVisibility rows
  | _ => Answer.ordered rows

/-- The answer to `q` from `closure`, the closure's modules in the importer's import order, for the kinds the closure
itself answers; `none` for the others (`closureLoads` from the modules' constants, `toolchainInfo` from the githash:
`Answer.closureLoads`, `Answer.toolchainInfo`). -/
def Question.closureAnswer (q : Question) (closure : Array ClosureEntry) : Option Digest :=
  match q.kind, q.field with
  | .module, _ => some <| (closure.find? (·.module == q.names[0]!)).elim .absent Answer.closureEntry
  | .modules, _ => some <| Answer.ordered (closure.map fun e => (e.module, Answer.closureEntry e))
  | .moduleIdx, _ => some <| (closure.findIdx? (·.module == q.names[0]!)).elim .absent Answer.moduleIdx
  | .moduleOrder, _ =>
    some <| match closure.findIdx? (·.module == q.names[0]!), closure.findIdx? (·.module == q.names[1]!) with
      | some i, some j => Answer.moduleOrder (i < j)
      | _, _ => .absent
  | .modulesUnder, .anyRuntimeIR =>
    some <| Answer.ofBool (closure.any fun e => q.names[0]!.isPrefixOf e.module && e.irPhases != .comptime)
  | .modulesUnder, _ =>
    some <| Answer.ordered <| closure.filterMap fun e =>
      if q.names[0]!.isPrefixOf e.module then some (e.module, Answer.closureEntry e) else none
  | _, _ => none

/-- The kinds byte of a provider (`kernelKind` 1, `extraKind` 2) for people: `def`, `compiled` or both. -/
def kindsLabel (kinds : UInt8) : String :=
  match kinds &&& 1 != 0, kinds &&& 2 != 0 with
  | true, true => "def, compiled"
  | true, false => "def"
  | false, true => "compiled"
  | false, false => "none"

/-- The answer `d` of `q` for people, when it is one of the few values the answer's definition enumerates (absent, a
namespace's visibility, a Boolean); `none` otherwise. -/
def Question.answerLabel? (q : Question) (d : Digest) : Option String :=
  if d == .absent then some (if q.kind == .modulesUnder && q.field == .anyRuntimeIR then "false" else "absent")
  else if q.kind == .ns && d == Answer.visibility .public then some "public"
  else if q.kind == .ns && d == Answer.visibility .private then some "private"
  else if q.kind == .modulesUnder && q.field == .anyRuntimeIR && d == Answer.ofBool true then some "true"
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
