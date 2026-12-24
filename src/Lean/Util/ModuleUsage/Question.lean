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

/-- The marker that starts the message of a decode error about an item a reader does not know (a question kind, a
selector, a field, a trace flag, a `.qcontrib` section or view): the record may be of a later format, which a reader
never reads in part. -/
def unknownItemMarker : String := "unknown item: "

/-- A decode error naming an item the reader does not know (`unknownItemMarker`). -/
def unknownItemError (what : String) : String := unknownItemMarker ++ what

/-- The unknown item a decode error names, if it is one (`unknownItemError`). -/
def unknownItem? (err : String) : Option String :=
  if err.startsWith unknownItemMarker then some (err.drop unknownItemMarker.length).toString else none

/-- The name C1 gives the kind, as `lake explain` prints it. -/
def QKind.label : QKind → String
  | .const => "const" | .resolve => "resolve" | .ns => "ns" | .entry => "entry" | .scope => "scope"
  | .modEntries => "modEntries" | .header => "header" | .index => "index" | .inst => "inst" | .code => "code"
  | .spec => "spec" | .whole => "whole" | .allConsts => "allConsts" | .allResolved => "allResolved"
  | .tables => "tables" | .inits => "inits" | .extra => "extra" | .closureLoads => "closureLoads"
  | .module => "module" | .modules => "modules" | .moduleIdx => "moduleIdx" | .moduleOrder => "moduleOrder"
  | .toolchainInfo => "toolchainInfo" | .modulesUnder => "modulesUnder"

/-- How many names a key of this kind holds; for `index`, the least number (`QKind.keyNamesOk`). Only `index` and
`spec` (two) keys also hold words. -/
def QKind.keyNames : QKind → Nat
  | .const | .resolve | .ns | .header | .index | .inst | .code | .whole | .extra | .module | .moduleIdx
  | .modulesUnder => 1
  | .entry | .scope | .modEntries | .moduleOrder => 2
  | .spec | .allConsts | .allResolved | .tables | .inits | .closureLoads | .modules | .toolchainInfo => 0

/-- Whether a key of kind `k` may hold `n` names: an `index` key holds its extension and then the names of its key
words (`IndexKeyWord.holdsName`), any number; every other kind exactly `keyNames`. -/
def QKind.keyNamesOk (k : QKind) (n : Nat) : Bool :=
  if k == .index then n ≥ 1 else n == k.keyNames

/-- What a `const` question asks of a constant (`semantic`, `exact`, `value`, `sig`), a `modulesUnder` question of
the closure modules under its prefix (`anyRuntimeIR`, `list`), or a `modules` question of the closure (`none`: every
module; `importAll`: the modules whose effective import has `importAll`); every other kind asks `none`. -/
inductive Field where
  | none | semantic | exact | value | sig | anyRuntimeIR | list | importAll
  deriving BEq, Hashable, Inhabited, Repr

def Field.tag : Field → UInt8
  | .none => 0 | .semantic => 1 | .exact => 2 | .value => 3 | .sig => 4 | .anyRuntimeIR => 5 | .list => 6
  | .importAll => 7

def Field.ofTag? : UInt8 → Option Field
  | 0 => some .none | 1 => some .semantic | 2 => some .exact | 3 => some .value | 4 => some .sig
  | 5 => some .anyRuntimeIR | 6 => some .list | 7 => some .importAll | _ => none

def Field.label : Field → String
  | .none => "" | .semantic => "semantic" | .exact => "exact" | .value => "value" | .sig => "sig"
  | .anyRuntimeIR => "anyRuntimeIR" | .list => "list" | .importAll => "importAll"

/-- The fields a question of kind `k` may ask. -/
def QKind.fields : QKind → Array Field
  | .const => #[.semantic, .exact, .value, .sig]
  | .modulesUnder => #[.anyRuntimeIR, .list]
  | .modules => #[.none, .importAll]
  | _ => #[.none]

/-- One body of data a closure module contributes through (R6): a non-module file's only view (`plain`), a `module`
file's `exported` view and its `private` view (what `import all` loads), and the `ir` view, the extension arrays of the
module's last IR part. A `.qcontrib` holds a complete row set per view: no view's row stands in for another's. -/
inductive View where
  | plain | exported | «private» | ir
  deriving BEq, Hashable, Inhabited, Repr

def View.tag : View → UInt8
  | .plain => 0 | .exported => 1 | .private => 2 | .ir => 3

def View.ofTag? : UInt8 → Option View
  | 0 => some .plain | 1 => some .exported | 2 => some .private | 3 => some .ir | _ => none

def View.label : View → String
  | .plain => "plain" | .exported => "exported" | .private => "private" | .ir => "ir"

/-- The accessor a read went through (R6), which chooses each contributor's view: `publicConst`, a constant lookup
while exporting (the public base, modules whose effective import is exported, through their exported view);
`privateConst`, one while not exporting (the private base, every module through its loaded view); `provider`, which
module provides a name (`getModuleIdxFor?`, loaded view); `loaded`, the extension arrays and states built from each
module's loaded data (`getModuleEntriesRaw`); `ir`, the IR arrays (`getModuleIREntriesRaw`, initializers). `closure`
marks the kinds answered from the closure itself (C1 rows 19 to 24), which read no contributor's rows. -/
inductive Selector where
  | closure | publicConst | privateConst | provider | loaded | ir
  deriving BEq, Hashable, Inhabited, Repr

def Selector.tag : Selector → UInt8
  | .closure => 0 | .publicConst => 1 | .privateConst => 2 | .provider => 3 | .loaded => 4 | .ir => 5

def Selector.ofTag? : UInt8 → Option Selector
  | 0 => some .closure | 1 => some .publicConst | 2 => some .privateConst | 3 => some .provider | 4 => some .loaded
  | 5 => some .ir | _ => none

def Selector.label : Selector → String
  | .closure => "closure" | .publicConst => "publicConst" | .privateConst => "privateConst"
  | .provider => "provider" | .loaded => "loaded" | .ir => "ir"

/-- Whether questions of kind `k` are answered from the closure itself (C1 rows 18 to 24), not through one accessor:
their selector is `closure`, and every other kind's is not. `closureLoads` reads each declarer through its loaded
view. -/
def QKind.ofClosure : QKind → Bool
  | .closureLoads | .module | .modules | .moduleIdx | .moduleOrder | .toolchainInfo | .modulesUnder => true
  | _ => false

/-- The selector a question of kind `k` is most often read through: `Question.render` names a question's selector only
when it is another. -/
def QKind.defaultSelector (k : QKind) : Selector :=
  if k.ofClosure then .closure else match k with
    | .const => .privateConst
    | .resolve => .provider
    | .code | .inits => .ir
    | _ => .loaded

/-- What a namespace question answers when the namespace exists (C1 row 3). -/
inductive NsVisibility where
  | «private» | «public»
  deriving BEq, Hashable, Inhabited, Repr

def NsVisibility.tag : NsVisibility → UInt8
  | .private => 1 | .public => 2

def NsVisibility.ofTag? : UInt8 → Option NsVisibility
  | 1 => some .private | 2 => some .public | _ => none

/-! The key of an `index` question (C1 row 8, S5a): names, the extension and then the names its key words hold;
words, the table, the mode (`IndexMode`) and the mode's words. Here only the words' shape; the keys themselves are
`Lean.ModuleUsage.Index`'s. -/

/-- What an `index` question reads, its second word: one strict retrieval (`getMatchCore`), one unification retrieval
(`getUnify`), whether the root has a bucket (`mayMatchPrefix`), the facts of a name, the theorems under a grind
symbol, or a root bucket's values (`getMatchLiberal`). -/
inductive IndexMode where
  | «match» | unify | probe | name | symbol | bucket
  deriving BEq, Hashable, Inhabited, Repr

def IndexMode.tag : IndexMode → UInt64
  | .match => 0 | .unify => 1 | .probe => 2 | .name => 3 | .symbol => 4 | .bucket => 5

def IndexMode.ofTag? : UInt64 → Option IndexMode
  | 0 => some .match | 1 => some .unify | 2 => some .probe | 3 => some .name | 4 => some .symbol | 5 => some .bucket
  | _ => none

def IndexMode.label : IndexMode → String
  | .match => "match" | .unify => "unify" | .probe => "probe" | .name => "name" | .symbol => "symbol"
  | .bucket => "bucket"

/-! One discrimination-tree key as one word: `tag ||| field << 8 ||| extra << 32`. Tags: `1` `*`, `2` other, `3`
arrow, `4` const, `5` fvar (no name: no imported entry has an fvar key), `6` nat literal, `7` string literal, `8`
projection; `field` the constructor's argument count (const, fvar, projection), `extra` a projection's field index.
Const and projection keys hold their name, a nat literal `.num .anonymous n`, a string literal `.str .anonymous s`.
The word `0` marks a position the retrieval never keyed, which has no children. -/
namespace IndexKeyWord
def unknown : UInt64 := 0
@[inline] def tag (w : UInt64) : UInt64 := w &&& 0xff
@[inline] def field (w : UInt64) : Nat := ((w >>> 8) &&& 0xffffff).toNat
@[inline] def extra (w : UInt64) : Nat := (w >>> 32).toNat
def holdsName (w : UInt64) : Bool := let t := tag w; t == 4 || t == 6 || t == 7 || t == 8
/-- The children a key has in a key tree, as `Key.arity` counts them. -/
def children (w : UInt64) : Nat :=
  match tag w with
  | 3 => 1
  | 4 | 5 => field w
  | 8 => 1 + field w
  | _ => 0
def known (w : UInt64) : Bool := 1 ≤ tag w && tag w ≤ 8
/-- Whether `w` is a key word C1 allows: a known tag, no field or extra bits a tag does not use. -/
def wellFormed (w : UInt64) : Bool :=
  match tag w with
  | 1 | 2 | 3 | 6 | 7 => w >>> 8 == 0
  | 4 | 5 => w >>> 32 == 0
  | 8 => true
  | _ => false
end IndexKeyWord

/-- The end of the key tree that starts at word `wi` and name `ni`: preorder, each position one word, a known key
followed by its `children` subtrees in the order the retrieval pops them (the last of `getKeyArgs`'s children first);
the word and name index after it. -/
partial def indexKeyTreeEnd (words : Array UInt64) (names : Array Name) (wi ni : Nat) : Except String (Nat × Nat) := do
  let some w := words[wi]? | throw "the key tree ends early"
  if w == IndexKeyWord.unknown then return (wi + 1, ni)
  unless IndexKeyWord.wellFormed w do throw s!"unknown key word {w}"
  let ni ← if IndexKeyWord.holdsName w then
      if ni < names.size then pure (ni + 1) else throw "the key tree lacks a name"
    else pure ni
  let mut pos := (wi + 1, ni)
  for _ in [0:IndexKeyWord.children w] do
    pos ← indexKeyTreeEnd words names pos.1 pos.2
  return pos

/-- Why an `index` question's key is not one C1 allows, if it is not. -/
def indexKeyMalformed? (names : Array Name) (words : Array UInt64) : Option String := Id.run do
  if words.size < 2 then return some s!"an index question has {words.size} words, fewer than 2"
  if words[0]! > 1 then return some s!"an index question's table is {words[0]!}"
  let some mode := IndexMode.ofTag? words[1]! | return some s!"an index question's mode is {words[1]!}"
  match mode with
  | .match | .unify =>
    match indexKeyTreeEnd words names 2 1 with
    | .error e => return some s!"an index {mode.label} question's key tree: {e}"
    | .ok (wi, ni) =>
      if wi != words.size || ni != names.size then
        return some s!"an index {mode.label} question holds more than its key tree"
      if words[2]! == IndexKeyWord.unknown then return some s!"an index {mode.label} question's root is unknown"
      return none
  | .probe | .bucket =>
    let w := words[2]?.getD IndexKeyWord.unknown
    if words.size != 3 || !IndexKeyWord.wellFormed w then
      return some s!"an index {mode.label} question holds not one key word"
    if names.size != (if IndexKeyWord.holdsName w then 2 else 1) then
      return some s!"an index {mode.label} question has {names.size} names"
    return none
  | .name | .symbol =>
    if names.size != 2 || words.size != 2 then
      return some s!"an index {mode.label} question has {names.size} names and {words.size} words, not 2 and 2"
    return none

/-- A key word for people: `*`, `◾`, `∀`, `Name/n`, `fvar/n`, a literal, `S.i/n`, or `?` for an unknown position. -/
def indexKeyWordText (w : UInt64) (n? : Option Name) : String :=
  let n := match n? with | some x => x.toString | none => "?"
  match IndexKeyWord.tag w with
  | 0 => "?" | 1 => "*" | 2 => "◾" | 3 => "∀"
  | 4 => s!"{n}/{IndexKeyWord.field w}"
  | 5 => s!"fvar/{IndexKeyWord.field w}"
  | 6 => match n? with | some (.num _ k) => toString k | _ => n
  | 7 => match n? with | some (.str _ s) => s.quote | _ => n
  | 8 => s!"{n}.{IndexKeyWord.extra w}/{IndexKeyWord.field w}"
  | t => s!"key{t}"

/-- The key tree at word `wi` and name `ni` for people: a key, then its children in brackets (`getKeyArgs`'s order). -/
partial def indexKeyTreeText (words : Array UInt64) (names : Array Name) (wi ni : Nat) : String × Nat × Nat :=
  let w := words[wi]?.getD IndexKeyWord.unknown
  if w == IndexKeyWord.unknown then ("?", wi + 1, ni) else
  let (n?, ni) := if IndexKeyWord.holdsName w then (names[ni]?, ni + 1) else (none, ni)
  let head := indexKeyWordText w n?
  let k := IndexKeyWord.children w
  if k == 0 then (head, wi + 1, ni) else Id.run do
    let mut pos := (wi + 1, ni)
    let mut kids : Array String := #[]
    for _ in [0:k] do
      let (t, wi', ni') := indexKeyTreeText words names pos.1 pos.2
      kids := kids.push t
      pos := (wi', ni')
    return (s!"{head} [{", ".intercalate kids.reverse.toList}]", pos.1, pos.2)

/-- The table word for people: `pre`/`post` (simp sets, simprocs), else its number. -/
def indexTableText (t : UInt64) : String := if t == 0 then "pre" else if t == 1 then "post" else toString t

/-- A question: what was asked of the imports, and through which accessor (R6). `names` and `words` are the key, as
`QKind.keyNamesOk` says: an `index` key is its extension and its keys' names, and words (table, mode, the mode's
words; `indexKeyMalformed?`), a `spec` key is the specialization key's digest as two words (`hi`, `lo`). A
`moduleOrder` key names two distinct modules in `Name.quickLt` order. A read through two selectors is two questions. -/
structure Question where
  kind : QKind
  names : Array Name := #[]
  words : Array UInt64 := #[]
  selector : Selector := .closure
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
by `Name.quickCmp` (the order of their ids in the name table), then the key's words, then the selector, then the
field. -/
def Question.cmp (a b : Question) : Ordering :=
  (compare a.kind.tag b.kind.tag).then <| (cmpArrays Name.quickCmp a.names b.names).then <|
    (cmpArrays compare a.words b.words).then <| (compare a.selector.tag b.selector.tag).then
      (compare a.field.tag b.field.tag)

instance : Ord Question := ⟨Question.cmp⟩

/-- The question as `lake explain` names it: its kind, its key's names and words, its field, and its selector when it
is not the kind's default (`QKind.defaultSelector`), such as `resolve Demo.helper` or `const Nat.add exact
@publicConst`. -/
def Question.render (q : Question) : String :=
  if q.kind == .index && q.names.size ≥ 1 && q.words.size ≥ 2 then
    let modeText := ((IndexMode.ofTag? q.words[1]!).map (·.label)).getD (toString q.words[1]!)
    let body := match IndexMode.ofTag? q.words[1]! with
      | some .name | some .symbol => match q.names[1]? with | some x => x.toString | none => "?"
      | some .probe | some .bucket => indexKeyWordText (q.words[2]?.getD 0) q.names[1]?
      | _ => (indexKeyTreeText q.words q.names 2 1).1
    s!"index {q.names[0]!} {indexTableText q.words[0]!} {modeText} {body}"
  else
  let s := q.names.foldl (fun s n => s ++ " " ++ n.toString) q.kind.label
  let s := q.words.foldl (fun s w => s ++ " " ++ toString w) s
  let s := if q.field == .none then s else s ++ " " ++ q.field.label
  if q.selector == q.kind.defaultSelector then s else s ++ s!" @{q.selector.label}"

instance : ToString Question := ⟨Question.render⟩

/-- Why `q` is no question C1 allows, if it is not: its key's shape, or a field its kind does not ask. -/
def Question.malformed? (q : Question) : Option String :=
  if !q.kind.keyNamesOk q.names.size then
    some s!"a {q.kind.label} question has {q.names.size} names, not {q.kind.keyNames}"
  else if q.kind == .spec && q.words.size != 2 then
    some s!"a spec question has {q.words.size} words, not 2"
  else if q.kind != .index && q.kind != .spec && !q.words.isEmpty then
    some s!"a {q.kind.label} question has words"
  else if !q.kind.fields.contains q.field then
    some s!"a {q.kind.label} question has field {if q.field == .none then "none" else q.field.label}"
  else if q.kind == .moduleOrder && !Name.quickLt q.names[0]! q.names[1]! then
    some "a moduleOrder question's modules are not two in Name.quickLt order"
  else if q.kind == .index && q.selector != .loaded then
    some s!"an index question has selector {q.selector.label}"
  else if q.kind == .index then indexKeyMalformed? q.names q.words
  else if q.kind.ofClosure != (q.selector == .closure) then
    some s!"a {q.kind.label} question has selector {q.selector.label}"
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

/-- The view through which a contributor serves a read of selector `s` (R6), given its effective import (`e`) and
whether it is a `module` file: `none` when it serves no such read (`publicConst` takes only contributors whose effective
import is exported; `closure` reads no contributor). The loaded view is `ImportedModule.mainModule?`'s: with data, the
`private` view of a `module` file imported with `all`, else its `exported` view, `plain` for a non-module file;
without data, the `ir` view. -/
def Selector.view? (s : Selector) (isModule : Bool) (e : ClosureEntry) : Option View :=
  let loaded : View :=
    if !e.hasData then .ir else if !isModule then .plain else if e.importAll then .private else .exported
  match s with
  | .closure => none
  | .publicConst => if e.isExported && e.hasData then some (if isModule then .exported else .plain) else none
  | .privateConst | .provider | .loaded => some loaded
  | .ir => some (if isModule && e.hasIR then .ir else loaded)

/-! The answers of C1, one definition each, which the compile's writer and Lake's answerer both compute. Every answer
other than `Digest.absent` is the digest of an `Enc` that starts with its kind's tag, so that answers of different
kinds never coincide. -/
namespace Answer

@[inline] def tagged (tag : String) (f : Enc → Enc) : Digest := (f (({} : Enc).str tag)).finish

/-- A Boolean answer: `Digest.absent` for `false` (nothing qualifies, R1). -/
def ofBool (b : Bool) : Digest := if b then tagged "true" id else .absent

/-- An `index` answer of mode `match`, `unify`, `bucket` or `symbol` (C1 row 8): the entry digests of the values the
read returned, in its order; `Digest.absent` when it returned none (R1); the unvouched marker when a digest is (R7). -/
def indexValues (ds : Array Digest) : Digest :=
  if ds.isEmpty then .absent
  else if ds.any (· == unvouchedDigest) then unvouchedDigest
  else tagged "index" (·.varray ds Enc.digest)

/-- The visibility of a namespace (C1 row 3). -/
def visibility : NsVisibility → Digest
  | .private => tagged "ns.private" id
  | .public => tagged "ns.public" id

/-- A contributor's `ns` item: the visibility Lean's namespace table gives a namespace a module registers, `public`
when the module's effective import is exported, else `private` (`namespacesExt`'s import callback). -/
def nsItem (isExported : Bool) : Digest := visibility (if isExported then .public else .private)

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

/-- Whether any of `ds` is the unvouched marker: a digest of a value that holds a reference (`objDigest` gives none), so
it cannot see a change of what the reference holds. An answer computed from one is unvouched too, and an unvouched
answer never holds (`Digest.vouchedEq`), so the module compiles. -/
def anyUnvouched (ds : Array Digest) : Bool := ds.any (· == unvouchedDigest)

/-- An ordered answer (R3): the contributors with an item under the key, each with its item, in the importer's
import order; `Digest.absent` when there is none (R1, R2), so a module that joins or leaves with no item changes
nothing; the unvouched marker when an item is. -/
def ordered (rows : Array (Name × Digest)) : Digest :=
  if rows.isEmpty then .absent
  else if anyUnvouched (rows.map (·.2)) then unvouchedDigest
  else tagged "ordered" (·.varray rows fun e (m, d) => e.name m |>.digest d)

/-- The answer of the first contributor in import order, the one Lean's environment uses when several declare one
name (`mergeModuleTreesLazy` keeps the first); `Digest.absent` when there is none. -/
def first (rows : Array (Name × Digest)) : Digest := rows[0]?.elim .absent (·.2)

/-- C1 row 18: per kernel name that two or more closure modules declare, every declarer with its exact digest, in
import order; the names in `Name.quickLt` order; `Digest.absent` when no name has two declarers. -/
def closureLoads (dups : Array (Name × Array (Name × Digest))) : Digest :=
  if dups.isEmpty then .absent
  else if dups.any (fun (_, ds) => anyUnvouched (ds.map (·.2))) then unvouchedDigest
  else tagged "closureLoads" (·.varray dups fun e (n, ds) => e.name n |>.varray ds fun e (m, d) => e.name m |>.digest d)

/-- C1 row 18's answer from `declarations`: each kernel constant a closure module declares, as (name, module, its
`const exact` digest), the modules in import order (a module declares a name when its row in the view the importer
loads has the kernel kind bit). Keeps the names two or more modules declare. -/
def closureLoadsOf (declarations : Array (Name × Name × Digest)) : Digest := Id.run do
  let mut byName : Std.HashMap Name (Array (Name × Digest)) := {}
  for (n, m, d) in declarations do
    byName := byName.alter n fun ds? => some ((ds?.getD #[]).push (m, d))
  let dups := byName.toArray.filter (·.2.size ≥ 2) |>.qsort fun a b => Name.quickLt a.1 b.1
  return closureLoads dups

/-- The visibility a namespace question answers from its contributors' items (`nsItem`): `public` if any gives
`public`, else `private` if any declares it, else absent. -/
def strongestVisibility (rows : Array (Name × Digest)) : Digest :=
  if rows.any (·.2 == visibility .public) then visibility .public
  else if rows.any (·.2 == visibility .private) then visibility .private
  else .absent

/-- A module's `allConsts` item (C1 row 13): each constant it shows, in `Name.quickLt` order, with its `semantic` and
`exact` digests. -/
def allConstsItem (consts : Array (Name × Digest × Digest)) : Digest :=
  if consts.any (fun (_, s, x) => s == unvouchedDigest || x == unvouchedDigest) then unvouchedDigest
  else tagged "allConsts" (·.varray consts fun e (n, s, x) => e.name n |>.digest s |>.digest x)

/-- A module's `allResolved` item (C1 row 14): each name it provides, in `Name.quickLt` order, with its kinds. -/
def allResolvedItem (names : Array (Name × UInt8)) : Digest :=
  tagged "allResolved" (·.varray names fun e (n, k) => e.name n |>.u8 k)

/-- A module's `spec` item (C1 row 11): the specialization its cache entry gives the key, the one the cache keeps. -/
def specItem (specialization : Name) : Digest := tagged "spec" (·.name specialization)

/-- A contributor's `inits` item (C1 row 16): the `[init]` declarations its initializer runner reads
(`Contrib.initsItem?`), in that order, each with its initializer (anonymous for an `IO Unit` initializer), their
digests and whether the declaration is `meta`. -/
def initsItem (inits : Array (Name × Name × Digest × Digest × Bool)) : Digest :=
  if inits.any (fun (_, _, dn, df, _) => dn == unvouchedDigest || df == unvouchedDigest) then unvouchedDigest
  else tagged "inits" (·.varray inits fun e (n, f, dn, df, m) => e.name n |>.name f |>.digest dn |>.digest df |>.bool m)

/-- The digest of the toolchain modules outside the compiler's identity that a closure holds (C1 R2): each such module
(`isCompilerModule` false), in the importer's import order, with its row (`outsideRow?`), the exact SHA-256 (64 hex
digits) that the toolchain's manifest lists for each of its files; `none` when it holds none. -/
def outside (modules : Array (Name × Array (String × String))) : Option Digest :=
  if modules.isEmpty then none else
    some <| tagged "outside" (·.varray modules fun e (m, parts) => e.name m |>.varray parts fun e (p, h) => e.str p |>.str h)

/-- An answer with a closure's `outside` digest mixed in. Every answer of a compile whose closure holds a toolchain module
outside the compiler's identity takes it, the absent answer included, so that any change to one such module changes
every answer. -/
def mixOutside (d : Digest) : Option Digest → Digest
  | none => d
  | some o => if d == unvouchedDigest then d else tagged "mixOutside" (·.digest d |>.digest o)

end Answer

/-- Whether `mod` is one of the compiler's modules, which `compilerDigest` (in the compile identity) binds byte for
byte (C3's identity projection): `Init`, `Std`, `Lean` and their submodules. Every other toolchain module (`Lake`,
`LeanChecker`, `LeanExport`, `LeanIR`, `Leanc`) is bound through `Answer.outside`. -/
def isCompilerModule (mod : Name) : Bool :=
  let root := mod.getRoot
  root == `Init || root == `Std || root == `Lean

/-- The parts of a module that an import loads (`ImportArtifacts`), by the extension of their files. -/
def toolchainPartExts : Array String := #["olean", "olean.server", "olean.private", "ir.sig", "ir"]

/-- The path of part `ext` of toolchain module `mod` under the toolchain's root, `/`-separated, as its manifest names
it. -/
def toolchainPartPath (mod : Name) (ext : String) : String :=
  "/".intercalate ("lib" :: "lean" :: mod.components.map (·.toString (escape := false))) ++ "." ++ ext

/-- The files of a toolchain module outside the compiler's identity whose exact SHA-256 every answer mixes
(`Answer.outside`): the parts an import loads, and the module's contribution record, from which a decision answers the
module's items. The record's output binding names the parts, but nothing reads its items back from them, so a record
edited with its manifest line must change every answer, as an edited part does. -/
def outsideExts : Array String := toolchainPartExts.push "qcontrib"

/-- Toolchain module `mod`'s row of `Answer.outside`: each of its files (`outsideExts`) that the toolchain's manifest
lists, with the exact SHA-256 it lists (`exact?`); `none` when it lists none of them. -/
def outsideRow? (exact? : String → Option String) (mod : Name) : Option (Name × Array (String × String)) :=
  let files := outsideExts.filterMap fun ext => (exact? (toolchainPartPath mod ext)).map (ext, ·)
  if files.isEmpty then none else some (mod, files)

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
  | .modules, .importAll =>
    some <| Answer.ordered <| closure.filterMap fun e =>
      if e.importAll then some (e.module, Answer.closureEntry e) else none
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

/-- A question's key, selector and field after its kind tag: the key's names (`Enc.uvar` count, then ids), its words
(`Enc.uvar` count, then `Enc.u64` each), the selector tag and the field tag. -/
def Enc.questionKey (e : Enc) (ids : Std.HashMap Name Nat) (q : Question) : Enc :=
  (q.names.foldl (fun e n => e.uvar ids[n]!) (e.uvar q.names.size) |>.varray q.words Enc.u64).u8 q.selector.tag
    |>.u8 q.field.tag

/-- A question as `Enc.u8` of its kind tag and `Enc.questionKey` wrote it, with its names as ids into a name table of
`size` names. The caller checks the rest of what C1 allows (`Question.malformed?`) once the names are known. -/
def Dec.questionIds (size : Nat) : Dec (QKind × Array Nat × Array UInt64 × Selector × Field) := do
  let t ← Dec.u8
  let some kind := QKind.ofTag? t | throw (unknownItemError s!"unknown question tag {t}")
  let n ← Dec.uvar
  unless kind.keyNamesOk n do throw s!"a {kind.label} question has {n} names, not {kind.keyNames}"
  let mut names := #[]
  for _ in [0:n] do names := names.push (← Dec.nameId size)
  let words ← Dec.words
  let s ← Dec.u8
  let some selector := Selector.ofTag? s | throw (unknownItemError s!"unknown selector {s}")
  let f ← Dec.u8
  let some field := Field.ofTag? f | throw (unknownItemError s!"unknown field {f}")
  return (kind, names, words, selector, field)

end Lean.ModuleUsage
