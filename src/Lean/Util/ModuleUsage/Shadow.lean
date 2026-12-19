/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Util.ModuleUsage.Basic
public import Lean.Meta.DiscrTree.Main
import Init.While

/-!
# Shadow records of the usage cutoff

A module's `.shadow` sidecar holds what its compile read that the usage data (`.usage`) covers only with a coarse
guard, recorded precisely, so that Lake can evaluate precise replacements of those guards beside the real decision and
measure what they would keep, without changing what any build does (`Lake.Module.logUsageShadow`):

- the closure guard (the closure digest of the `.usage`): reads of the module list (`moduleList`) and of single modules'
  presence (`members`), the modules of the closure with `[init]` entries, each with its `moduleDigest` (`initMods`),
  the order of the closure's toolchain imports and of its order-sensitive providers (`order`, with `orderWs`), the
  whole order (`fullOrder`), the
  closure's cross-module compiler tables (`tables`), and the providers of each specialization-cache key it looked up in
  import order (`specProviders`);
- the per-class instance guard: each instance query by the keys its retrieval computed (`instQueries`), with the classes
  whose queries could not be recorded (`instWholes`).

It also holds what an importer's check reads of the module itself: its own table digest (`table`), whether it has
`[init]` entries (`hasInit`), and its own instance entries with their keys (`instEntries`).

Lean writes the sidecar beside the `.usage` when `LEAN_USAGE_SHADOW` is set (`ModuleUsage.writeUsage`), and its header
binds it to the `.usage` written with it (`usage`, `Digest.ofBytes` of its bytes), which the module's usage key binds to
its `.olean`. The definitions here are shared by the writer and Lake's check, so that both compute each digest alike.
-/

public section

namespace Lean.ModuleUsage.Shadow
open Meta DiscrTree

/-- The format version of the `.shadow` sidecar; Lake reads a sidecar of any other version as absent. -/
def version : Nat := 1

/-- `k` encoded injectively. -/
def keyEnc (e : Enc) : Key → Enc
  | .star => e.u8 0
  | .other => e.u8 1
  | .lit (.natVal n) => e.u8 2 |>.nat n
  | .lit (.strVal s) => e.u8 3 |>.str s
  | .const c a => e.u8 4 |>.name c |>.nat a
  | .fvar f a => e.u8 5 |>.name f.name |>.nat a
  | .arrow => e.u8 6
  | .proj s i a => e.u8 7 |>.name s |>.nat i |>.nat a

/-- An instance query: the keys its retrieval computed (`DiscrTree.getUnifyKeys`), each at its position, sorted by
position, each position once. -/
abbrev Query := Array (Array Nat × Key)

/-- Whether position `p` sorts before `q`: lexicographically. -/
def posLt (p q : Array Nat) : Bool := Id.run do
  for i in [0:min p.size q.size] do
    if p[i]! != q[i]! then return p[i]! < q[i]!
  return p.size < q.size

/-- The query of the keys `keys` (`DiscrTree.getUnifyKeys`, which lists a position once for each branch that looked at
it), encoded: sorted by position, each position once. -/
def queryBytes (keys : Array (Array Nat × Key)) : ByteArray :=
  let sorted := keys.qsort (fun a b => posLt a.1 b.1)
  let q := sorted.foldl (init := (#[] : Query)) fun q pk =>
    if q.back?.any (·.1 == pk.1) then q else q.push pk
  (({} : Enc).array q fun e (p, k) => keyEnc (e.nats p) k).buf

/-- A key path (an entry's `keys`), encoded. -/
def keysBytes (keys : Array Key) : ByteArray :=
  (({} : Enc).array keys keyEnc).buf

/-- A position in the bytes the decoders read. -/
private abbrev Dec := StateT Nat (Except String)

private def u8 (b : ByteArray) : Dec UInt8 := do
  let i ← get
  unless i < b.size do throw "truncated"
  set (i + 1)
  return b[i]!

private def u64 (b : ByteArray) : Dec UInt64 := do
  let i ← get
  unless i + 8 ≤ b.size do throw "truncated"
  set (i + 8)
  return b[i]!.toUInt64 ||| (b[i + 1]!.toUInt64 <<< 8) ||| (b[i + 2]!.toUInt64 <<< 16) |||
    (b[i + 3]!.toUInt64 <<< 24) ||| (b[i + 4]!.toUInt64 <<< 32) ||| (b[i + 5]!.toUInt64 <<< 40) |||
    (b[i + 6]!.toUInt64 <<< 48) ||| (b[i + 7]!.toUInt64 <<< 56)

private def str (b : ByteArray) : Dec String := do
  let n := (← u64 b).toNat
  let i ← get
  unless i + n ≤ b.size do throw "truncated"
  set (i + n)
  match String.fromUTF8? (b.extract i (i + n)) with
  | some s => return s
  | none => throw "a string that is not UTF-8"

private def nat (b : ByteArray) : Dec Nat := do
  let s ← str b
  match s.toNat? with
  | some n => if toString n == s then return n else throw s!"expected a natural number, got {s}"
  | none => throw s!"expected a natural number, got {s}"

private def name (b : ByteArray) : Dec Name := do
  let count ← nat b
  let mut n := Name.anonymous
  for _ in [0:count] do
    match ← u8 b with
    | 1 => n := n.str (← str b)
    | 2 => n := n.num (← nat b)
    | t => throw s!"a name component with tag {t}"
  return n

private def key (b : ByteArray) : Dec Key := do
  match ← u8 b with
  | 0 => return .star
  | 1 => return .other
  | 2 => return .lit (.natVal (← nat b))
  | 3 => return .lit (.strVal (← str b))
  | 4 =>
    let c ← name b
    return .const c (← nat b)
  | 5 =>
    let f ← name b
    return .fvar ⟨f⟩ (← nat b)
  | 6 => return .arrow
  | 7 =>
    let s ← name b
    let i ← nat b
    return .proj s i (← nat b)
  | t => throw s!"a key with tag {t}"

private def array {α : Type} (b : ByteArray) (f : Dec α) : Dec (Array α) := do
  let count ← nat b
  let mut out := #[]
  for _ in [0:count] do
    out := out.push (← f)
  return out

/-- `x` run on all of `b`: an error if it fails or leaves bytes. -/
private def decodeAll {α : Type} (b : ByteArray) (x : Dec α) : Except String α := do
  let (a, i) ← x.run 0
  unless i == b.size do throw "trailing bytes"
  return a

/-- The query that `queryBytes` encoded into `b`. -/
def queryOfBytes (b : ByteArray) : Except String Query :=
  decodeAll b <| array b do
    let p ← array b (nat b)
    return (p, ← key b)

/-- The key path that `keysBytes` encoded into `b`. -/
def keysOfBytes (b : ByteArray) : Except String (Array Key) :=
  decodeAll b (array b (key b))

/-- `b` as lowercase hex digits, two per byte. -/
def bytesHex (b : ByteArray) : String :=
  let digit (n : UInt8) : Char := if n < 10 then Char.ofNat (48 + n.toNat) else Char.ofNat (87 + n.toNat)
  b.foldl (init := "") fun s x => (s.push (digit (x >>> 4))).push (digit (x &&& 15))

/-- The bytes that `bytesHex` wrote as `s`, if `s` is such a string. -/
def bytesOfHex? (s : String) : Option ByteArray := do
  -- hex digits are ASCII: each is one byte of the string's UTF-8
  let value (c : UInt8) : Option UInt8 :=
    if 48 ≤ c && c ≤ 57 then some (c - 48)
    else if 97 ≤ c && c ≤ 102 then some (c - 87)
    else none
  let cs := s.toUTF8
  guard (cs.size % 2 == 0)
  let mut out := ByteArray.emptyWithCapacity (cs.size / 2)
  for i in [0:cs.size / 2] do
    out := out.push ((← value cs[2 * i]!) <<< 4 ||| (← value cs[2 * i + 1]!))
  return out

/--
Whether `getUnify` could return an entry whose key path is `entry` (an instance entry's `keys`) from a tree it queried
with the keys `query` (a `Query`, as a map from position to key). The walk is `getUnify`'s along the one branch of
`entry` (`DiscrTree.getUnify`, `process`): a query star matches the entry's whole subterm, an entry star a whole query
subterm, and other keys must be equal. `false` only where the walk meets, at a position the query recorded, a key that
is not a star and differs from the entry's; at a position the query recorded no key for (the tree had no child there
when the query ran) the entry is taken as reachable, as it is on a path the walk cannot follow. For an entry of the
tree the query ran on, the walk takes the branches `getUnify` took, so the answer is exact; only an entry the tree did
not hold can meet a position without a key.
-/
def unifyReachable (query : Std.HashMap (Array Nat) Key) (entry : Array Key) : Bool := Id.run do
  let some k0 := query[(#[] : Array Nat)]? | return true
  if k0 == .star then return true
  let some e0 := entry[0]? | return true
  -- the root's star bucket (`getStarResult`)
  if e0 == .star then return true
  if e0 != k0 then return false
  let mut todo : Array (Array Nat) := (Array.range k0.arity).map fun j => #[j]
  let mut skip := 0
  let mut i := 1
  -- each step takes one key of `entry` or returns
  for _ in [0:entry.size + 1] do
    if skip > 0 then
      let some ek := entry[i]? | return true
      skip := skip - 1 + ek.arity
      i := i + 1
      continue
    if todo.isEmpty then return i == entry.size
    let some ek := entry[i]? | return true
    let p := todo.back!
    todo := todo.pop
    let some k := query[p]? | return true
    if k == .star then
      skip := ek.arity
      i := i + 1
    else if ek == .star then
      i := i + 1
    else if ek == k then
      todo := todo ++ (Array.range k.arity).map fun j => p.push j
      i := i + 1
    else
      return false
  return true

/-- The query `q` as `unifyReachable` reads it. -/
def Query.toMap (q : Query) : Std.HashMap (Array Nat) Key :=
  q.foldl (fun m (p, k) => m.insert p k) {}

/-- The class an instance entry is indexed under: the constant of the first key of its path, as the usage data groups
instance entries (`ImportReadDigests.extInsts`). -/
def instanceClass? (keys : Array Key) : Option Name :=
  match (keys[0]? : Option Key) with
  | some (Key.const cls _) => some cls
  | _ => none

/--
The digest of the instance entries that `query` could reach (`unifyReachable`) among `modules`, each module with its
instance entries of the query's class (key path and entry digest), in import order: the modules with a reachable entry,
in order, each with its reachable entries' digests in order (`readClosureDigest`). The writer computes it from the
imported modules' entries, Lake from each closure module's own `.shadow` (`instEntries`).
-/
def reachableDigest (query : Std.HashMap (Array Nat) Key) (modules : Array (Name × Array (Array Key × Digest))) :
    Digest :=
  readClosureDigest <| modules.filterMap fun (m, entries) =>
    let ds := entries.filterMap fun (keys, d) => if unifyReachable query keys then some d else none
    if ds.isEmpty then none else some (m, (({} : Enc).array ds Enc.digest).finish)

/--
The modules of a closure in the order of `EnvironmentHeader.moduleNames` (each after its imports, once), with each
module that `importsOf` gives no imports for as a leaf: the writer and Lake both call it on a module's direct imports
(`roots`) with the imports of each workspace module and none for a toolchain module, so that a toolchain module stands
where the closure first imports it from the workspace, its own imports, which the Lean githash pins, left out. Both
sides see the same workspace modules in the same order as the full load order, as no toolchain module imports one.
-/
def leafOrder (roots : Array Name) (importsOf : Name → Array Name) : Array Name := Id.run do
  -- `Init` itself is left out: Lean lists it among a module's imports even when the header leaves it implicit, and Lake
  -- does not; every module not marked `prelude` imports it, before anything else
  let importsOf (m : Name) : Array Name := (importsOf m).filter (· != `Init)
  let mut entered : Std.HashSet Name := {}
  let mut out : Array Name := #[]
  for r in roots.filter (· != `Init) do
    if entered.contains r then continue
    entered := entered.insert r
    -- each entry: a module, its imports, and how many of them the walk has entered
    let mut stack : Array (Name × Array Name × Nat) := #[(r, importsOf r, 0)]
    while !stack.isEmpty do
      let (m, cs, k) := stack.back!
      if h : k < cs.size then
        stack := stack.pop.push (m, cs, k + 1)
        let c := cs[k]
        unless entered.contains c do
          entered := entered.insert c
          stack := stack.push (c, importsOf c, 0)
      else
        stack := stack.pop
        out := out.push m
  return out

/-- A digest of `order`, the modules in order. -/
def orderDigest (order : Array Name) : Digest :=
  (({} : Enc).array order Enc.name).finish

/--
Whether a workspace module's extension rows (`ImportReadDigests.extMods`, `.extScopes`, `.extInsts`) hold an entry of
an extension, namespace or class that the importer read over its closure (`readStates`, `readScopes`,
`readInstances`): the order of such modules reaches the importer's reads.
-/
def contributes (states : Std.HashSet Name) (scopes : Std.HashSet (Name × Name)) (classes : Std.HashSet Name)
    (extMods : Array (Name × Digest)) (extScopes : Array (Name × Name × Digest)) (extInsts : Array (Name × Digest)) :
    Bool :=
  extMods.any (states.contains ·.1) || extScopes.any (fun (e, ns, _) => scopes.contains (e, ns)) ||
    extInsts.any (classes.contains ·.1)

/-- For each key identity in `keys`, a digest of its providers among `modules` (in import order, each with its
`specKeys`): `specProviders` with the providers in import order rather than by name, so that the digest pins which
provider wins (the last in import order) without the closure digest. -/
def orderedSpecProviders (keys : Array Digest) (modules : Array (Name × Array (Digest × Name))) :
    Array (Digest × Digest) := Id.run do
  let wanted : Std.HashSet Digest := keys.foldl (·.insert ·) {}
  let mut providers : Std.HashMap Digest (Array (Name × Name)) := {}
  for (m, ks) in modules do
    for (k, n) in ks do
      if wanted.contains k then providers := providers.alter k fun o => some ((o.getD #[]).push (m, n))
  return keys.map fun k =>
    (k, (({} : Enc).array (providers.getD k #[]) fun e (m, n) => e.name m |>.name n).finish)

/-- `n` as JSON: its components, root first, each a string or a number, as the `.usage` writes names. -/
def nameToJson (n : Name) : Json :=
  .arr <| n.components.toArray.map fun c => match c with
    | .str _ s => .str s
    | .num _ k => toJson k
    | .anonymous => .null

/-- The name `nameToJson` wrote as `j`. -/
def nameOfJson? (j : Json) : Except String Name := do
  let cs ← j.getArr?
  cs.foldlM (init := Name.anonymous) fun n c => match c with
    | .str s => pure (n.str s)
    | .num _ => do pure (n.num (← fromJson? c))
    | _ => throw "expected a name component"

/-- What a module's `.shadow` holds (the module docstring describes each field). -/
structure Record where
  usage : Digest
  githash : String
  complete : Bool
  table : Digest
  tableEmpty : Bool
  hasInit : Bool
  instEntries : Array (Name × Array Key × Digest)
  moduleList : Bool
  members : Array (Name × Bool)
  initMods : Array (Name × Digest)
  orderWs : Array Name
  order : Digest
  fullOrder : Digest
  tables : Digest
  specProviders : Array (Digest × Digest)
  instQueries : Array (Name × Query × Digest)
  instWholes : Array Name

/-- `r` as the JSON object a `.shadow` holds. -/
def Record.toJson (r : Record) : Json :=
  let names (ns : Array Name) : Json := .arr (ns.map nameToJson)
  Json.mkObj [
    ("version", Lean.toJson version),
    ("usage", Lean.toJson r.usage),
    ("githash", Lean.toJson r.githash),
    ("complete", Lean.toJson r.complete),
    ("table", Lean.toJson r.table),
    ("tableEmpty", Lean.toJson r.tableEmpty),
    ("hasInit", Lean.toJson r.hasInit),
    ("instEntries", .arr <| r.instEntries.map fun (c, ks, d) =>
      .arr #[nameToJson c, .str (bytesHex (keysBytes ks)), Lean.toJson d]),
    ("moduleList", Lean.toJson r.moduleList),
    ("members", .arr <| r.members.map fun (m, p) => .arr #[nameToJson m, Lean.toJson p]),
    ("initMods", .arr <| r.initMods.map fun (m, d) => .arr #[nameToJson m, Lean.toJson d]),
    ("orderWs", names r.orderWs),
    ("order", Lean.toJson r.order),
    ("fullOrder", Lean.toJson r.fullOrder),
    ("tables", Lean.toJson r.tables),
    ("specProviders", .arr <| r.specProviders.map fun (k, d) => .arr #[Lean.toJson k, Lean.toJson d]),
    ("instQueries", .arr <| r.instQueries.map fun (c, q, d) =>
      .arr #[nameToJson c, .str (bytesHex (queryBytes q)), Lean.toJson d]),
    ("instWholes", names r.instWholes)]

/-- The record a `.shadow` of this `version` holds as `j`, or an error. -/
def Record.ofJson? (j : Json) : Except String Record := do
  let v : Nat ← j.getObjValAs? Nat "version"
  unless v == version do throw s!"shadow record version {v}, expected {version}"
  let names (f : String) : Except String (Array Name) := do (← j.getObjValAs? (Array Json) f).mapM nameOfJson?
  let hexOf (s : String) : Except String ByteArray :=
    match bytesOfHex? s with
    | some b => pure b
    | none => throw s!"expected hex digits, got {s}"
  let instEntries : Array (Name × Array Key × Digest) ←
    (← j.getObjValAs? (Array Json) "instEntries").mapM fun e => do
      let #[c, ks, d] ← e.getArr? | throw "expected an instance entry"
      return (← nameOfJson? c, ← keysOfBytes (← hexOf (← ks.getStr?)), ← fromJson? d)
  let members : Array (Name × Bool) ← (← j.getObjValAs? (Array Json) "members").mapM fun e => do
    let #[m, p] ← e.getArr? | throw "expected a member read"
    return (← nameOfJson? m, ← fromJson? p)
  let specProviders : Array (Digest × Digest) ← (← j.getObjValAs? (Array Json) "specProviders").mapM fun e => do
    let #[k, d] ← e.getArr? | throw "expected a specialization key"
    return (← fromJson? k, ← fromJson? d)
  let instQueries : Array (Name × Query × Digest) ←
    (← j.getObjValAs? (Array Json) "instQueries").mapM fun e => do
      let #[c, q, d] ← e.getArr? | throw "expected an instance query"
      return (← nameOfJson? c, ← queryOfBytes (← hexOf (← q.getStr?)), ← fromJson? d)
  let initMods : Array (Name × Digest) ← (← j.getObjValAs? (Array Json) "initMods").mapM fun e => do
    let #[m, d] ← e.getArr? | throw "expected an [init] module"
    return (← nameOfJson? m, ← fromJson? d)
  return {
    usage := ← j.getObjValAs? Digest "usage"
    githash := ← j.getObjValAs? String "githash"
    complete := ← j.getObjValAs? Bool "complete"
    table := ← j.getObjValAs? Digest "table"
    tableEmpty := ← j.getObjValAs? Bool "tableEmpty"
    hasInit := ← j.getObjValAs? Bool "hasInit"
    instEntries
    moduleList := ← j.getObjValAs? Bool "moduleList"
    members
    initMods
    orderWs := ← names "orderWs"
    order := ← j.getObjValAs? Digest "order"
    fullOrder := ← j.getObjValAs? Digest "fullOrder"
    tables := ← j.getObjValAs? Digest "tables"
    specProviders
    instQueries
    instWholes := ← names "instWholes" }

end Lean.ModuleUsage.Shadow
