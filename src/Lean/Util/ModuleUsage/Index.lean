/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Util.ModuleUsage.Contrib
public import Lean.Meta.DiscrTree.Recorded
public import Lean.Data.Json.FromToJson
import Init.While
public section

/-!
# `index` questions: keys, rows and the builtin roots (C1 row 8, C2 `index`, C3; S5a)

What the compile's writer and Lake's answerer share beside the retrieval itself (`Lean.Meta.DiscrTree.Recorded`): a
discrimination-tree key as an `IndexKeyWord` and the name it holds, a recorded query's key tree and an entry's key path
in that form, an `index` question as an `IndexAsk`, and the toolchain's builtin roots
(`lib/lean/usage-builtin-roots.json`).
-/

namespace Lean.ModuleUsage
open Lean.Meta.DiscrTree (Key RecordedKeys)

/-- `k` as a key word and the name it holds (`IndexKeyWord`); `none` for a key whose fields do not fit a word. -/
def indexKeyWord? (k : Key) : Option (UInt64 × Option Name) :=
  let fits (a : Nat) : Bool := a < 0x1000000
  match k with
  | .star => some (1, none)
  | .other => some (2, none)
  | .arrow => some (3, none)
  | .const n a => if fits a then some ((4 : UInt64) ||| (a.toUInt64 <<< 8), some n) else none
  | .fvar _ a => if fits a then some ((5 : UInt64) ||| (a.toUInt64 <<< 8), none) else none
  | .lit (.natVal n) => some (6, some (.num .anonymous n))
  | .lit (.strVal s) => some (7, some (.str .anonymous s))
  | .proj s i a =>
    if fits a && i < 0x100000000 then some ((8 : UInt64) ||| (a.toUInt64 <<< 8) ||| (i.toUInt64 <<< 32), some s)
    else none

/-- The key a key word and its name stand for (`indexKeyWord?`'s inverse), `none` for no key. An fvar key holds no
identity: no imported entry has an fvar key, so the walks never compare one with another. -/
def indexKeyOfWord? (w : UInt64) (n? : Option Name) : Option Key :=
  match IndexKeyWord.tag w, n? with
  | 1, none => some .star
  | 2, none => some .other
  | 3, none => some .arrow
  | 4, some n => some (.const n (IndexKeyWord.field w))
  | 5, none => some (.fvar ⟨.anonymous⟩ (IndexKeyWord.field w))
  | 6, some (.num .anonymous k) => some (.lit (.natVal k))
  | 7, some (.str .anonymous s) => some (.lit (.strVal s))
  | 8, some s => some (.proj s (IndexKeyWord.extra w) (IndexKeyWord.field w))
  | _, _ => none

/-- Recorded keys as an `index` question's key tree (`indexKeyTreeEnd`): preorder from position 0, each position its
key word, a known key followed by its children in the order the retrieval pops them (the last of `getKeyArgs`'s first),
`IndexKeyWord.unknown` for a position never keyed; with the names the words hold, in order. `none` when a key does not
fit a word or a position's children are not its key's arity. -/
partial def encodeIndexKeys (q : RecordedKeys) : Option (Array UInt64 × Array Name) :=
  go 0 (#[], #[])
where
  go (p : Nat) (acc : Array UInt64 × Array Name) : Option (Array UInt64 × Array Name) := do
    match q[p]? with
    | some (some (k, args)) =>
      let (w, n?) ← indexKeyWord? k
      guard (args.size == IndexKeyWord.children w)
      let mut acc := (acc.1.push w, match n? with | some n => acc.2.push n | none => acc.2)
      for a in args.reverse do acc ← go a acc
      return acc
    | _ => return (acc.1.push IndexKeyWord.unknown, acc.2)

/-- The key tree at word `wi` and name `ni` (`encodeIndexKeys`) as recorded keys, with the word and name index after
it. -/
partial def decodeIndexKeys (words : Array UInt64) (names : Array Name) (wi ni : Nat) :
    Except String (RecordedKeys × Nat × Nat) := do
  let (_, wi, ni, q) ← go wi ni #[]
  return (q, wi, ni)
where
  go (wi ni : Nat) (q : RecordedKeys) : Except String (Nat × Nat × Nat × RecordedKeys) := do
    let some w := words[wi]? | throw "the key tree ends early"
    let me := q.size
    let q := q.push none
    if w == IndexKeyWord.unknown then return (me, wi + 1, ni, q)
    let (n?, ni) := if IndexKeyWord.holdsName w then (names[ni]?, ni + 1) else (none, ni)
    let some k := indexKeyOfWord? w n? | throw s!"key word {w} with name {n?} is no key"
    let mut pos := (wi + 1, ni)
    let mut q := q
    let mut kids : Array Nat := #[]
    for _ in [0:IndexKeyWord.children w] do
      let (c, wi', ni', q') ← go pos.1 pos.2 q
      kids := kids.push c
      pos := (wi', ni')
      q := q'
    return (me, pos.1, pos.2, q.set! me (some (k, kids.reverse)))

/-- An entry's key path (`DiscrTree.mkPath`'s keys, as inserted) as key words and names; `none` when a key does not fit
a word. -/
def indexPathWords? (keys : Array Key) : Option (Array UInt64 × Array Name) :=
  keys.foldlM (init := (#[], #[])) fun (ws, ns) k => do
    let (w, n?) ← indexKeyWord? k
    return (ws.push w, match n? with | some n => ns.push n | none => ns)

/-- The key path at word `wi` and name `ni` (`indexPathWords?`): keys until the path is complete (each key adds its
arity to the positions still to come), with the word and name index after it. -/
def decodeIndexPath (words : Array UInt64) (names : Array Name) (wi ni : Nat) :
    Except String (Array Key × Nat × Nat) := do
  let mut keys := #[]
  let mut todo := 1
  let mut wi := wi
  let mut ni := ni
  while todo > 0 do
    let some w := words[wi]? | throw "the key path ends early"
    let (n?, ni') := if IndexKeyWord.holdsName w then (names[ni]?, ni + 1) else (none, ni)
    let some k := indexKeyOfWord? w n? | throw s!"key word {w} with name {n?} is no key"
    keys := keys.push k
    todo := todo - 1 + k.arity
    wi := wi + 1
    ni := ni'
  return (keys, wi, ni)

/-- An `index` question as the writer asks it and Lake reads it: the extension, the table, the mode, and the mode's
key: recorded keys (`match`, `unify`), one key (`probe`, `bucket`) or a name (`name`, `symbol`). -/
structure IndexAsk where
  ext : Name
  table : UInt64
  mode : IndexMode
  keys : RecordedKeys := #[]
  key : Key := .star
  name : Name := .anonymous
  deriving Inhabited

/-- The question of `a`; `none` when one of its keys does not fit a key word. -/
def IndexAsk.toQuestion? (a : IndexAsk) : Option Question := do
  let (ws, ns) ← match a.mode with
    | .match | .unify => encodeIndexKeys a.keys
    | .probe | .bucket => do let (w, n?) ← indexKeyWord? a.key; pure (#[w], n?.toArray)
    | .name | .symbol => pure (#[], #[a.name])
  return { kind := .index, names := #[a.ext] ++ ns, words := #[a.table, a.mode.tag] ++ ws, selector := .loaded }

/-- The `IndexAsk` of an `index` question, or why it is none (`Question.malformed?`). -/
def IndexAsk.ofQuestion? (q : Question) : Except String IndexAsk := do
  unless q.kind == .index do throw s!"a {q.kind.label} question is no index question"
  if let some e := q.malformed? then throw e
  let ext := q.names[0]!
  let table := q.words[0]!
  let some mode := IndexMode.ofTag? q.words[1]! | throw "unknown index mode"
  match mode with
  | .match | .unify =>
    let (keys, _, _) ← decodeIndexKeys q.words q.names 2 1
    return { ext, table, mode, keys }
  | .probe | .bucket =>
    let w := q.words[2]!
    let some key := indexKeyOfWord? w (if IndexKeyWord.holdsName w then q.names[1]? else none)
      | throw s!"key word {w} is no key"
    return { ext, table, mode, key }
  | .name | .symbol => return { ext, table, mode, name := q.names[1]! }

/-! The builtin roots (C3, S5a): per indexed extension the toolchain registers and per table, the root keys of the trie
its state starts from, which a probe sees in every compile of that `compilerDigest` (`lib/lean/usage-builtin-roots.json`,
`lean --usage-builtin-roots`). -/

/-- The builtin roots of a toolchain: each extension it registers with, per table, its root keys sorted by `Key.lt`. -/
structure BuiltinRoots where
  extensions : Array (Name × Array (Array Key)) := #[]
  deriving Inhabited

def BuiltinRoots.version : Nat := 1

private def rootsNameJson (n : Name) : Json :=
  Json.arr <| n.components.toArray.map fun
    | .str _ s => Json.str s
    | .num _ k => Json.num (JsonNumber.fromNat k)
    | .anonymous => Json.null

private def rootsNameOfJson? (j : Json) : Except String Name := do
  let cs ← j.getArr?
  cs.foldlM (init := Name.anonymous) fun n c =>
    match c with
    | .str s => pure (.str n s)
    | .num k => if k.exponent == 0 && k.mantissa ≥ 0 then pure (.num n k.mantissa.toNat) else throw "not a name"
    | _ => throw "not a name"

/-- The file's JSON: `{"extensions":[[name,[[key,...],...]],...],"version":1}`, a name as its components (strings and
numbers), a key as `[word]` or `[word,name]` (`indexKeyWord?`), extensions in `Name.quickLt` order. -/
def BuiltinRoots.toJson (r : BuiltinRoots) : Json :=
  let key (k : Key) : Json :=
    match indexKeyWord? k with
    | some (w, some n) => Json.arr #[Json.num (JsonNumber.fromNat w.toNat), rootsNameJson n]
    | some (w, none) => Json.arr #[Json.num (JsonNumber.fromNat w.toNat)]
    | none => Json.null
  let exts := r.extensions.qsort (Name.quickLt ·.1 ·.1)
  Json.mkObj [("version", Json.num (JsonNumber.fromNat BuiltinRoots.version)),
    ("extensions", Json.arr <| exts.map fun (n, tables) =>
      Json.arr #[rootsNameJson n, Json.arr (tables.map fun ks => Json.arr (ks.map key))])]

/-- The file's bytes: `toJson`, compressed (no whitespace, object keys sorted), and a newline. -/
def BuiltinRoots.render (r : BuiltinRoots) : String := r.toJson.compress ++ "\n"

/-- Reads the file's JSON (`toJson`), refusing another version or a key that is no key word. -/
def BuiltinRoots.ofJson? (j : Json) : Except String BuiltinRoots := do
  let v ← j.getObjValAs? Nat "version"
  unless v == BuiltinRoots.version do throw s!"usage-builtin-roots version {v}, not {BuiltinRoots.version}"
  let exts ← (← j.getObjVal? "extensions").getArr?
  let exts ← exts.mapM fun e => do
    let #[n, tables] := (← e.getArr?) | throw "an extension is not [name, tables]"
    let tables ← (← tables.getArr?).mapM fun t => do
      (← t.getArr?).mapM fun k => do
        let ws ← k.getArr?
        let w ← (ws[0]?.getD Json.null).getNat?
        let n? ← match ws[1]? with | some j => some <$> rootsNameOfJson? j | none => pure none
        let some key := indexKeyOfWord? w.toUInt64 n? | throw s!"key word {w} is no key"
        return key
    return (← rootsNameOfJson? n, tables)
  return { extensions := exts }

/-- Whether `k` is a builtin root of table `table` of extension `ext`; an extension the file does not list has none:
one the toolchain does not register starts empty, or its registration makes every keyed read whole. -/
def BuiltinRoots.has (r : BuiltinRoots) (ext : Name) (table : UInt64) (k : Key) : Bool :=
  match r.extensions.find? (·.1 == ext) with
  | some (_, tables) => (tables[table.toNat]?.getD #[]).contains k
  | none => false

end Lean.ModuleUsage
