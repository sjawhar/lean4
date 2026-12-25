/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Util.ModuleUsage.Trace
public import Lean.Util.ModuleUsage.Kinds.Parser
public import Lean.Setup
import Init.While
public section

/-!
A module's contribution record, the `.qcontrib` record (`lean --qcontrib`; C2): what the module's own outputs give
each question's answer, per view (R6), so that Lake answers questions without loading an `.olean`. A function of the
module's own outputs only: its size grows with the module, never with its closure.

Version 1, in `Enc`'s encoding (`Enc.uvar` for counts and ids): the magic `QCTB`; the version; the module's name
(`Enc.name`); its flag bits (1 `isModule`, 2 `isPrelude`, 4 `sealedRead`, 8 `sealedInternals`, 16 `complete`, 32
`reconstructed`); the sealed readers its compile named (`Enc.name` each, in `Name.quickLt` order, each once); its direct
imports in header order, each its module (`Enc.name`) and flag bits (1 `all`, 2 exported, 4 `meta`); the output
binding, each part's name (`Enc.str`) and SHA-256 (`Enc.bytes`, 32 bytes) in order of name; the views the record holds,
each its tag and its `moduleDigest` (`Enc.digest`, the digest of `Contrib.viewBytes`), in order of tag, each once; then
the name table (`Enc.nameTable`) and the sections in the order of `Contrib`'s fields, each row its view's tag first,
sorted by (view tag, key), each key once per view, names as ids: `consts` (name, kinds, the `semantic`, `exact`, `value`
and `sig` digests), `namespaces` (name, visibility), `entries` (extension, declaration, digest), `scopedEntries`
(extension, namespace, digest), `modEntries` (extension, digest), `index` (extension, words, digest), `instances`
(class, digest), `code` (name, digest), `spec` (two words, digest), `whole` (extension, digest), `tables` (a digest),
`inits` (declaration, initializer, their digests, and `meta` as `Enc.bool`), `header` (a digest); and `byCommand`, per
command that set any key, its index and its rows (section tag, view tag, names, words, `Enc.opt` of the new value's
digest, `none` for a removal), in order of index and of row. Then, to the record's end, the S5 sections that hold rows,
each its tag (`Enc.u8`, its kind's C1 tag) and its rows (`Enc.varray`), tags strictly increasing: 25 `tokens` (token
as a name), 26 `grammar` (category, key, role as `Enc.uvar`, digest), 27 `category` (category, digest), 28 `keyed`
(table, key, digest). A reader refuses a section tag it does not know, naming it.
-/

namespace Lean.ModuleUsage

/-- A constant as a view of the module shows it: its kinds byte, and its digest per field (`Digest.absent` when the
view holds none). -/
structure ConstRow where
  view : View
  name : Name
  kinds : UInt8
  semantic : Digest := Digest.absent
  exact : Digest := Digest.absent
  value : Digest := Digest.absent
  sig : Digest := Digest.absent
  deriving BEq, Inhabited, Repr

/-- A section of a contribution record, as a `byCommand` row names it. -/
inductive Section where
  | consts | namespaces | entries | scopedEntries | modEntries | index | instances | code | spec | whole | tables
  | inits | header | tokens | grammar | category | keyed
  deriving BEq, Hashable, Inhabited, Repr

def Section.tag : Section → UInt8
  | .consts => 1 | .namespaces => 2 | .entries => 3 | .scopedEntries => 4 | .modEntries => 5 | .index => 6
  | .instances => 7 | .code => 8 | .spec => 9 | .whole => 10 | .tables => 11 | .inits => 12 | .header => 13
  | .tokens => 25 | .grammar => 26 | .category => 27 | .keyed => 28

def Section.ofTag? : UInt8 → Option Section
  | 1 => some .consts | 2 => some .namespaces | 3 => some .entries | 4 => some .scopedEntries
  | 5 => some .modEntries | 6 => some .index | 7 => some .instances | 8 => some .code | 9 => some .spec
  | 10 => some .whole | 11 => some .tables | 12 => some .inits | 13 => some .header | 25 => some .tokens
  | 26 => some .grammar | 27 => some .category | 28 => some .keyed | _ => Option.none

/-- Why a `byCommand` row of a parser-table section (25 to 28) is no row C2 allows, if it is not: its view (no `ir`
rows), its key's name count, its words, or its role; nothing for a row of any other section. -/
def parserDeltaMalformed? (s : Section) (v : View) (names : Nat) (words : Array UInt64) : Option String :=
  let shape : Option (Nat × Nat) := match s with
    | .tokens | .category => some (1, 0) | .grammar => some (2, 1) | .keyed => some (2, 0) | _ => Option.none
  match shape with
  | Option.none => Option.none
  | some (n, w) =>
    if v == .ir then some s!"a section {s.tag} row of view ir"
    else if names != n then some s!"a section {s.tag} row has {names} names, not {n}"
    else if words.size != w then some s!"a section {s.tag} row has {words.size} words, not {w}"
    else if s == .grammar && words[0]! > 2 then some s!"a grammar row has role {words[0]!}, not 0, 1 or 2"
    else Option.none

/-- A key a command set in one section and view, with the new value's digest, `none` when the command removed it (C1
R4: the local part of an answer is a fold of these). -/
structure DeltaRow where
  sec : Section
  view : View
  names : Array Name := #[]
  words : Array UInt64 := #[]
  value : Option Digest
  deriving BEq, Inhabited, Repr

/-- The keys one command set, in order of section tag, view tag, names and words, each once. -/
structure CommandDelta where
  idx : Nat
  rows : Array DeltaRow
  deriving BEq, Inhabited, Repr

/-- How a contribution record was written: by the module's own compile, or by the toolchain build's readback of the
module's written parts and source header (C3 step 4), for a toolchain module, which stage 0's `lean` compiles. -/
inductive Provenance where
  | compiled | reconstructed
  deriving BEq, Inhabited, Repr

/-- A module's contribution record (C2). Every row carries its view (R6), and each view the record lists in
`moduleDigest` has a complete row set: a key a view lacks has no row in it, whatever another view holds. Each section is
sorted by (view tag, key), each key once per view. -/
structure Contrib where
  module : Name
  provenance : Provenance := .compiled
  isModule : Bool
  isPrelude : Bool
  /-- The direct imports in header order, as Lean's header parse gives them, the implicit `Init` included. -/
  imports : Array Import
  /-- Each part an importer loads (`olean`, `olean.server`, `olean.private`, `ir.sig`, `ir`) with its SHA-256, in
  order of part name; written by the compile before this record. -/
  outputs : Array (String × ByteArray)
  /-- The module's compile read past the seal, or was refused a descriptor. -/
  sealedRead : Bool := false
  /-- The module is one of the sealed set's internals (`Lean.sealedDataReaders`). -/
  sealedInternals : Bool := false
  /-- The module's recording was complete. -/
  complete : Bool := true
  /-- The readers past the seal that the compile named (`sealedReadsOf`, with `refusedDescriptor.<ext>` for each
  refused descriptor), in `Name.quickLt` order, each once; empty unless `sealedRead`. -/
  sealedReaders : Array Name := #[]
  /-- The views the record holds, in order of tag, each with its `moduleDigest`: the digest of that view's section rows
  (`Contrib.viewBytes`), the answer of an `extra` question through it. -/
  moduleDigest : Array (View × Digest) := #[]
  consts : Array ConstRow := #[]
  namespaces : Array (View × Name × NsVisibility) := #[]
  /-- Per (extension, declaration): the digest of the module's entries for that declaration. -/
  entries : Array (View × Name × Name × Digest) := #[]
  /-- Per (extension, namespace): the digest of the module's scoped entries for that namespace. -/
  scopedEntries : Array (View × Name × Name × Digest) := #[]
  /-- Per extension: the digest of the module's entries. -/
  modEntries : Array (View × Name × Digest) := #[]
  /-- Per (extension, key words): the digest of the module's entries at that index key. -/
  index : Array (View × Name × Array UInt64 × Digest) := #[]
  /-- Per class: the digest of the module's instances of it. -/
  instances : Array (View × Name × Digest) := #[]
  code : Array (View × Name × Digest) := #[]
  /-- Per specialization key (two words): the digest of the module's entry. -/
  spec : Array (View × Array UInt64 × Digest) := #[]
  whole : Array (View × Name × Digest) := #[]
  /-- The digest of the module's cross-module compiler tables, less the derived constants of its own declarations;
  no row in a view where they are empty (C1 R2). -/
  tables : Array (View × Digest) := #[]
  /-- The module's `[init]` declarations, per view: each declaration with its initializer (anonymous for an `IO Unit`
  initializer), their digests (in the `ir` view the digests of their IR declarations, in the others their node
  digests; `Digest.absent` where there is none), and whether the declaration is `meta` (its IR phases are not
  `runtime`), in order of declaration. -/
  inits : Array (View × Name × Name × Digest × Digest × Bool) := #[]
  /-- The digest of the module's header. -/
  header : Array (View × Digest) := #[]
  byCommand : Array CommandDelta := #[]
  /-- The module's exported global tokens (C1 row 25), each as `Name.mkSimple`. -/
  tokens : Array (View × Name) := #[]
  /-- Per (category, key, role): the module's `grammar` item (C1 row 26). -/
  grammar : Array (View × Name × Name × GrammarRole × Digest) := #[]
  /-- Per category the module declares: its `category` item (C1 row 27). -/
  categories : Array (View × Name × Digest) := #[]
  /-- Per (keyed table, key): the module's `keyed` item (C1 row 28). -/
  keyed : Array (View × Name × Name × Digest) := #[]
  deriving BEq, Inhabited

def Contrib.version : Nat := 1

def Contrib.magic : ByteArray := "QCTB".toUTF8

/-- The version of a `.qcontrib` record (`recordVersion?`). -/
def Contrib.version? (bytes : ByteArray) : Option Nat := recordVersion? Contrib.magic bytes

/-- The `moduleDigest` of view `v`, if the record holds that view. -/
def Contrib.moduleDigest? (c : Contrib) (v : View) : Option Digest :=
  (c.moduleDigest.find? (·.1 == v)).map (·.2)

/-- Every name the sections refer to. -/
def Contrib.sectionNames (c : Contrib) : Array Name :=
  let ns := c.consts.map (·.name) ++ c.namespaces.map (·.2.1)
  let ns := c.entries.foldl (fun acc (_, x, y, _) => acc.push x |>.push y) ns
  let ns := c.scopedEntries.foldl (fun acc (_, x, y, _) => acc.push x |>.push y) ns
  let ns := ns ++ c.modEntries.map (·.2.1) ++ c.index.map (·.2.1) ++ c.instances.map (·.2.1) ++ c.code.map (·.2.1) ++
    c.whole.map (·.2.1)
  let ns := c.inits.foldl (fun acc (_, n, f, _) => acc.push n |>.push f) ns
  let ns := c.byCommand.foldl (fun acc d => d.rows.foldl (fun acc r => acc ++ r.names) acc) ns
  let ns := ns ++ c.tokens.map (·.2)
  let ns := c.grammar.foldl (fun acc (_, x, y, _) => acc.push x |>.push y) ns
  let ns := ns ++ c.categories.map (·.2.1)
  c.keyed.foldl (fun acc (_, x, y, _) => acc.push x |>.push y) ns

/-- The bytes `moduleDigest` covers for view `v`: that view's rows of every section, in the sections' order, names as
`Enc.name`. Not `byCommand`, whose command indices move with every command added before them in any view, and which no
importer reads (R4): an exported view's digest must not move with a private declaration's command. Not the parser-table
sections (25 to 28): their rows evaluate the module's parser entries, so they are computed after the compile's reads are
taken, when the `.olean` that carries `moduleDigest` is written already; the module's entries of those tables are in its
`whole` rows, which `moduleDigest` covers. -/
def Contrib.viewBytes (c : Contrib) (v : View) : ByteArray :=
  let rows {α : Type} (xs : Array α) (view : α → View) : Array α := xs.filter (view · == v)
  (({} : Enc).u8 v.tag
    |>.varray (rows c.consts (·.view)) (fun e r => e.name r.name |>.u8 r.kinds |>.digest r.semantic
      |>.digest r.exact |>.digest r.value |>.digest r.sig)
    |>.varray (rows c.namespaces (·.1)) (fun e (_, n, vis) => e.name n |>.u8 vis.tag)
    |>.varray (rows c.entries (·.1)) (fun e (_, x, y, d) => e.name x |>.name y |>.digest d)
    |>.varray (rows c.scopedEntries (·.1)) (fun e (_, x, y, d) => e.name x |>.name y |>.digest d)
    |>.varray (rows c.modEntries (·.1)) (fun e (_, x, d) => e.name x |>.digest d)
    |>.varray (rows c.index (·.1)) (fun e (_, x, w, d) => e.name x |>.varray w Enc.u64 |>.digest d)
    |>.varray (rows c.instances (·.1)) (fun e (_, x, d) => e.name x |>.digest d)
    |>.varray (rows c.code (·.1)) (fun e (_, x, d) => e.name x |>.digest d)
    |>.varray (rows c.spec (·.1)) (fun e (_, w, d) => e.varray w Enc.u64 |>.digest d)
    |>.varray (rows c.whole (·.1)) (fun e (_, x, d) => e.name x |>.digest d)
    |>.varray (rows c.tables (·.1)) (fun e (_, d) => e.digest d)
    |>.varray (rows c.inits (·.1)) (fun e (_, n, f, dn, df, m) => e.name n |>.name f |>.digest dn |>.digest df |>.bool m)
    |>.varray (rows c.header (·.1)) (fun e (_, d) => e.digest d)).buf

/-- Every digest of view `v`'s rows, in `viewBytes`'s order. -/
def Contrib.viewDigests (c : Contrib) (v : View) : Array Digest := Id.run do
  let mut ds : Array Digest := #[]
  for r in c.consts do if r.view == v then ds := ds.push r.semantic |>.push r.exact |>.push r.value |>.push r.sig
  for (w, _, _, d) in c.entries do if w == v then ds := ds.push d
  for (w, _, _, d) in c.scopedEntries do if w == v then ds := ds.push d
  for (w, _, d) in c.modEntries do if w == v then ds := ds.push d
  for (w, _, _, d) in c.index do if w == v then ds := ds.push d
  for (w, _, d) in c.instances do if w == v then ds := ds.push d
  for (w, _, d) in c.code do if w == v then ds := ds.push d
  for (w, _, d) in c.spec do if w == v then ds := ds.push d
  for (w, _, d) in c.whole do if w == v then ds := ds.push d
  for (w, d) in c.tables do if w == v then ds := ds.push d
  for (w, _, _, dn, df, _) in c.inits do if w == v then ds := ds.push dn |>.push df
  for (w, d) in c.header do if w == v then ds := ds.push d
  return ds

/-- View `v`'s `moduleDigest`: the digest of its rows (`viewBytes`), or the unvouched marker when any of its rows'
digests is (a value that holds a reference, which `objDigest` cannot see into): the default `extra` item and every
answer built from it then never holds, as an unvouched row's own answers never do. -/
def Contrib.viewDigest (c : Contrib) (v : View) : Digest :=
  if Answer.anyUnvouched (c.viewDigests v) then unvouchedDigest else Digest.ofBytes (c.viewBytes v)

/-- `c` holding views `vs`, each with its `moduleDigest` computed from its rows (`viewDigest`). -/
def Contrib.withViews (c : Contrib) (vs : Array View) : Contrib :=
  let c := { c with moduleDigest := #[] }
  { c with moduleDigest := (vs.qsort (·.tag < ·.tag)).map fun v => (v, c.viewDigest v) }

/-- `c` with the parser-table sections (25 to 28) holding `rows` in each of the data views `views`, sorted as the record
sorts its sections: by view tag, then by key, names by `Name.quickLt` (the order of their ids). The module's exports of
the parser table and the keyed tables are the same at every level, so every data view holds the same rows. -/
def Contrib.withParserRows (c : Contrib) (views : Array View) (rows : ParserRows) : Contrib :=
  let views := views.qsort (·.tag < ·.tag)
  let tokens := (rows.tokens.map Name.mkSimple).qsort Name.quickLt
  { c with
    tokens := views.foldl (init := #[]) fun acc v => acc ++ tokens.map (v, ·)
    grammar := views.foldl (init := #[]) fun acc v => acc ++ rows.grammar.map fun (x, y, r, d) => (v, x, y, r, d)
    categories := views.foldl (init := #[]) fun acc v => acc ++ rows.categories.map fun (x, d) => (v, x, d)
    keyed := views.foldl (init := #[]) fun acc v => acc ++ rows.keyed.map fun (x, y, d) => (v, x, y, d) }

/-- `c` bound to `outputs`, each part's name and SHA-256, put in order of name: the output binding replaced, nothing
else, so the views' `moduleDigest` stays as it is. -/
def Contrib.rebind (c : Contrib) (outputs : Array (String × ByteArray)) : Contrib :=
  { c with outputs := outputs.qsort (·.1 < ·.1) }

/-- The bytes of `c`. Each field is written as given: a record whose sections are not sorted and unique, whose rows
name a view it does not list, or whose `moduleDigest` is not its views' (`withViews`), encodes to bytes `decode?`
refuses. -/
def Contrib.encode (c : Contrib) : ByteArray :=
  let flags : UInt8 := (if c.isModule then 1 else 0) ||| (if c.isPrelude then 2 else 0) |||
    (if c.sealedRead then 4 else 0) ||| (if c.sealedInternals then 8 else 0) ||| (if c.complete then 16 else 0) |||
    (if c.provenance == .reconstructed then 32 else 0)
  let names := nameTableOf c.sectionNames
  let ids := nameIds names
  let nid (e : Enc) (n : Name) : Enc := e.uvar ids[n]!
  let e := ((⟨Contrib.magic⟩ : Enc).uvar Contrib.version).name c.module |>.u8 flags
    |>.varray c.sealedReaders Enc.name
    |>.varray c.imports (fun e i => e.name i.module |>.u8 ((if i.importAll then 1 else 0) |||
      (if i.isExported then 2 else 0) ||| (if i.isMeta then 4 else 0)))
    |>.varray c.outputs (fun e (p, h) => e.str p |>.bytes h)
    |>.varray c.moduleDigest (fun e (v, d) => e.u8 v.tag |>.digest d)
    |>.nameTable names
    |>.varray c.consts (fun e r => (nid (e.u8 r.view.tag) r.name).u8 r.kinds |>.digest r.semantic
      |>.digest r.exact |>.digest r.value |>.digest r.sig)
    |>.varray c.namespaces (fun e (v, n, vis) => (nid (e.u8 v.tag) n).u8 vis.tag)
    |>.varray c.entries (fun e (v, x, y, d) => (nid (nid (e.u8 v.tag) x) y).digest d)
    |>.varray c.scopedEntries (fun e (v, x, y, d) => (nid (nid (e.u8 v.tag) x) y).digest d)
    |>.varray c.modEntries (fun e (v, x, d) => (nid (e.u8 v.tag) x).digest d)
    |>.varray c.index (fun e (v, x, w, d) => (nid (e.u8 v.tag) x).varray w Enc.u64 |>.digest d)
    |>.varray c.instances (fun e (v, x, d) => (nid (e.u8 v.tag) x).digest d)
    |>.varray c.code (fun e (v, x, d) => (nid (e.u8 v.tag) x).digest d)
    |>.varray c.spec (fun e (v, w, d) => (e.u8 v.tag).varray w Enc.u64 |>.digest d)
    |>.varray c.whole (fun e (v, x, d) => (nid (e.u8 v.tag) x).digest d)
    |>.varray c.tables (fun e (v, d) => e.u8 v.tag |>.digest d)
    |>.varray c.inits (fun e (v, n, f, dn, df, m) => (nid (nid (e.u8 v.tag) n) f).digest dn |>.digest df |>.bool m)
    |>.varray c.header (fun e (v, d) => e.u8 v.tag |>.digest d)
    |>.varray c.byCommand fun e d => e.uvar d.idx |>.varray d.rows fun e r =>
      e.u8 r.sec.tag |>.u8 r.view.tag |>.varray r.names nid |>.varray r.words Enc.u64 |>.opt r.value Enc.digest
  let sec {α : Type} (e : Enc) (s : Section) (rows : Array α) (f : Enc → α → Enc) : Enc :=
    if rows.isEmpty then e else (e.u8 s.tag).varray rows f
  let e := sec e .tokens c.tokens fun e (v, t) => nid (e.u8 v.tag) t
  let e := sec e .grammar c.grammar fun e (v, x, y, r, d) => (nid (nid (e.u8 v.tag) x) y).uvar r.toNat |>.digest d
  let e := sec e .category c.categories fun e (v, x, d) => (nid (e.u8 v.tag) x).digest d
  let e := sec e .keyed c.keyed fun e (v, x, y, d) => (nid (nid (e.u8 v.tag) x) y).digest d
  e.buf

/-- Reads `count` rows with `row`, refusing a row that does not come after the one before it by `cmp`; `what` names
the section. -/
private def Dec.sortedRows {α : Type} (what : String) (cmp : α → α → Ordering) (row : Dec α) : Dec (Array α) := do
  let n ← Dec.uvar
  let mut rows := #[]
  for _ in [0:n] do
    let r ← row
    if let some p := rows.back? then
      match cmp p r with
      | .lt => pure ()
      | .eq => throw s!"{what} holds a key twice"
      | .gt => throw s!"{what} is not sorted by key"
    rows := rows.push r
  return rows

/-- A view tag, which must name one of `views`. -/
private def Dec.view (views : Array View) : Dec View := do
  let t ← Dec.u8
  let some v := View.ofTag? t | throw s!"unknown view {t}"
  unless views.contains v do throw s!"a row of view {v.label}, which the record does not list"
  return v

private def Contrib.decodeM : Dec Contrib := do
  Dec.recordStart Contrib.magic ".qcontrib" Contrib.version
  let module ← Dec.name
  let flags ← Dec.u8
  unless flags &&& ~~~63 == 0 do throw s!"unknown flag bits {flags}"
  let mut sealedReaders : Array Name := #[]
  for _ in [0:(← Dec.uvar)] do
    let n ← Dec.name
    if let some p := sealedReaders.back? then
      unless Name.quickLt p n do throw "the sealed readers are not in Name.quickLt order, or one is twice"
    sealedReaders := sealedReaders.push n
  let mut imports : Array Import := #[]
  for _ in [0:(← Dec.uvar)] do
    let m ← Dec.name
    let b ← Dec.u8
    unless b &&& ~~~7 == 0 do throw s!"the import of {m} has unknown flag bits {b}"
    imports := imports.push
      { module := m, importAll := b &&& 1 != 0, isExported := b &&& 2 != 0, isMeta := b &&& 4 != 0 }
  let outputs ← Dec.sortedRows "the output binding" (fun (a b : String × ByteArray) => compare a.1 b.1) do
    return (← Dec.str, ← Dec.bytesOf 32 "an output's SHA-256")
  let views ← Dec.sortedRows "the views" (fun (a b : View × Digest) => compare a.1.tag b.1.tag) do
    let t ← Dec.u8
    let some v := View.ofTag? t | throw s!"unknown view {t}"
    return (v, ← Dec.digest)
  let vs := views.map (·.1)
  let names ← Dec.nameTable
  let nm (i : Nat) : Name := names[i]!
  let nid := Dec.nameId names.size
  let vw := Dec.view vs
  let consts ← Dec.sortedRows "consts"
    (fun (a b : View × Nat × UInt8 × Digest × Digest × Digest × Digest) =>
      (compare a.1.tag b.1.tag).then (compare a.2.1 b.2.1)) do
    return (← vw, ← nid, ← Dec.u8, ← Dec.digest, ← Dec.digest, ← Dec.digest, ← Dec.digest)
  let namespaces ← Dec.sortedRows "namespaces"
    (fun (a b : View × Nat × NsVisibility) => (compare a.1.tag b.1.tag).then (compare a.2.1 b.2.1)) do
    let v ← vw
    let n ← nid
    let t ← Dec.u8
    let some vis := NsVisibility.ofTag? t | throw s!"unknown visibility {t}"
    return (v, n, vis)
  let pairs (what : String) : Dec (Array (View × Nat × Nat × Digest)) :=
    Dec.sortedRows what
      (fun a b => (compare a.1.tag b.1.tag).then <| (compare a.2.1 b.2.1).then (compare a.2.2.1 b.2.2.1)) do
      return (← vw, ← nid, ← nid, ← Dec.digest)
  let singles (what : String) : Dec (Array (View × Nat × Digest)) :=
    Dec.sortedRows what (fun a b => (compare a.1.tag b.1.tag).then (compare a.2.1 b.2.1)) do
      return (← vw, ← nid, ← Dec.digest)
  let perView (what : String) : Dec (Array (View × Digest)) :=
    Dec.sortedRows what (fun a b => compare a.1.tag b.1.tag) do
      return (← vw, ← Dec.digest)
  let entries ← pairs "entries"
  let scopedEntries ← pairs "scopedEntries"
  let modEntries ← singles "modEntries"
  let index ← Dec.sortedRows "index"
    (fun (a b : View × Nat × Array UInt64 × Digest) =>
      (compare a.1.tag b.1.tag).then <| (compare a.2.1 b.2.1).then (cmpArrays compare a.2.2.1 b.2.2.1)) do
    return (← vw, ← nid, ← Dec.words, ← Dec.digest)
  let instances ← singles "instances"
  let code ← singles "code"
  let spec ← Dec.sortedRows "spec"
    (fun (a b : View × Array UInt64 × Digest) => (compare a.1.tag b.1.tag).then (cmpArrays compare a.2.1 b.2.1)) do
    let v ← vw
    let w ← Dec.words
    unless w.size == 2 do throw s!"a spec key has {w.size} words, not 2"
    return (v, w, ← Dec.digest)
  let whole ← singles "whole"
  let tables ← perView "tables"
  let inits ← Dec.sortedRows "inits"
    (fun (a b : View × Nat × Nat × Digest × Digest × Bool) => (compare a.1.tag b.1.tag).then (compare a.2.1 b.2.1)) do
    let v ← vw
    let n ← nid
    let f ← nid
    let dn ← Dec.digest
    let df ← Dec.digest
    let m ← Dec.u8
    unless m ≤ 1 do throw s!"an inits row's meta flag is {m}"
    return (v, n, f, dn, df, m == 1)
  let header ← perView "header"
  let mut byCommand : Array CommandDelta := #[]
  for _ in [0:(← Dec.uvar)] do
    let idx ← Dec.uvar
    if let some p := byCommand.back? then
      unless p.idx < idx do throw "byCommand is not in order of command index"
    let rows ← Dec.sortedRows s!"command {idx}'s delta"
      (fun (a b : Section × View × Array Nat × Array UInt64 × Option Digest) =>
        (compare a.1.tag b.1.tag).then <| (compare a.2.1.tag b.2.1.tag).then <|
          (cmpArrays compare a.2.2.1 b.2.2.1).then (cmpArrays compare a.2.2.2.1 b.2.2.2.1)) do
      let t ← Dec.u8
      let some s := Section.ofTag? t | throw s!"unknown section {t}"
      let v ← vw
      let n ← Dec.uvar
      let mut ns := #[]
      for _ in [0:n] do ns := ns.push (← nid)
      let words ← Dec.words
      if let some why := parserDeltaMalformed? s v ns.size words then throw s!"command {idx}'s delta: {why}"
      return (s, v, ns, words, ← Dec.optDigest)
    if rows.isEmpty then throw s!"command {idx} has an empty delta"
    byCommand := byCommand.push
      { idx, rows := rows.map fun (sec, view, ns, words, value) => { sec, view, names := ns.map nm, words, value } }
  -- the S5 sections, each tag once and in increasing order, to the record's end
  let pv : Dec View := do
    let v ← vw
    if v == .ir then throw "a parser-table row of view ir"
    return v
  let mut tokens : Array (View × Nat) := #[]
  let mut grammar : Array (View × Nat × Nat × GrammarRole × Digest) := #[]
  let mut categories : Array (View × Nat × Digest) := #[]
  let mut keyed : Array (View × Nat × Nat × Digest) := #[]
  let mut last : UInt8 := 14
  while (← get) < (← read).size do
    let t ← Dec.u8
    unless t > last do throw s!"the .qcontrib section {t} comes after section {last}"
    last := t
    match Section.ofTag? t with
    | some .tokens =>
      tokens ← Dec.sortedRows "tokens"
        (fun (a b : View × Nat) => (compare a.1.tag b.1.tag).then (compare a.2 b.2)) do return (← pv, ← nid)
      if tokens.isEmpty then throw "the tokens section holds no row"
    | some .grammar =>
      grammar ← Dec.sortedRows "grammar"
        (fun (a b : View × Nat × Nat × GrammarRole × Digest) => (compare a.1.tag b.1.tag).then <|
          (compare a.2.1 b.2.1).then <| (compare a.2.2.1 b.2.2.1).then (compare a.2.2.2.1 b.2.2.2.1)) do
        let v ← pv
        let x ← nid
        let y ← nid
        let r ← Dec.uvar
        unless r ≤ 2 do throw s!"a grammar row has role {r}, not 0, 1 or 2"
        return (v, x, y, r.toUInt8, ← Dec.digest)
      if grammar.isEmpty then throw "the grammar section holds no row"
    | some .category =>
      categories ← Dec.sortedRows "category"
        (fun (a b : View × Nat × Digest) => (compare a.1.tag b.1.tag).then (compare a.2.1 b.2.1)) do
        return (← pv, ← nid, ← Dec.digest)
      if categories.isEmpty then throw "the category section holds no row"
    | some .keyed =>
      keyed ← Dec.sortedRows "keyed"
        (fun (a b : View × Nat × Nat × Digest) =>
          (compare a.1.tag b.1.tag).then <| (compare a.2.1 b.2.1).then (compare a.2.2.1 b.2.2.1)) do
        return (← pv, ← nid, ← nid, ← Dec.digest)
      if keyed.isEmpty then throw "the keyed section holds no row"
    | _ => throw s!"unknown .qcontrib section {t}"
  Dec.done
  let c : Contrib := {
    module, imports, outputs, moduleDigest := views, sealedReaders
    isModule := flags &&& 1 != 0, isPrelude := flags &&& 2 != 0, sealedRead := flags &&& 4 != 0,
    sealedInternals := flags &&& 8 != 0, complete := flags &&& 16 != 0,
    provenance := if flags &&& 32 != 0 then .reconstructed else .compiled,
    consts := consts.map fun (view, n, kinds, semantic, exact, value, sig) =>
      { view, name := nm n, kinds, semantic, exact, value, sig },
    namespaces := namespaces.map fun (v, n, vis) => (v, nm n, vis),
    entries := entries.map fun (v, x, y, d) => (v, nm x, nm y, d),
    scopedEntries := scopedEntries.map fun (v, x, y, d) => (v, nm x, nm y, d),
    modEntries := modEntries.map fun (v, x, d) => (v, nm x, d),
    index := index.map fun (v, x, w, d) => (v, nm x, w, d),
    instances := instances.map fun (v, x, d) => (v, nm x, d),
    code := code.map fun (v, x, d) => (v, nm x, d),
    whole := whole.map fun (v, x, d) => (v, nm x, d),
    inits := inits.map fun (v, n, f, dn, df, m) => (v, nm n, nm f, dn, df, m),
    spec, tables, header, byCommand
    tokens := tokens.map fun (v, t) => (v, nm t)
    grammar := grammar.map fun (v, x, y, r, d) => (v, nm x, nm y, r, d)
    categories := categories.map fun (v, x, d) => (v, nm x, d)
    keyed := keyed.map fun (v, x, y, d) => (v, nm x, nm y, d) }
  checkNamesUsed names c.sectionNames
  for (v, d) in views do
    unless c.viewDigest v == d do throw s!"the moduleDigest of view {v.label} is not its rows' digest"
  return c

/-- Reads the bytes `Contrib.encode` writes, refusing any others: another magic or version, a record over 256 MiB, a
view's `moduleDigest` that is not the digest of its rows, a row of a view the record does not list, a section out of
order or with a key twice in a view, sealed readers out of order or twice, and trailing bytes. -/
def Contrib.decode? (bytes : ByteArray) : Except String Contrib :=
  Dec.run Contrib.decodeM bytes

/-- `q` as `Contrib.items` keys it: its kind, key and field, whatever its selector, which chooses the view the item
comes from (R6) rather than the item. -/
def Question.itemKey (q : Question) : Question := { q with selector := .closure }

/-- Each question view `v` of `c` holds an item under, with the item, keyed by `Question.itemKey`: what `c` gives the
answer of each question that `Question.combine` answers (C1, R2: a view with no item under a key gives nothing, and no
other view's row stands in for it). A constant gives each `const` field whose digest it holds and its `resolve` item
(`Answer.resolve` of this module and its kinds); a namespace its `nsItem`, which depends on whether `c`'s effective
import is exported (`isExported`); the `allConsts` item covers every constant of the view with a `semantic` digest and
the `allResolved` item every constant of the view, in `Name.quickLt` order; `extra` gives the view's `moduleDigest` of a
`compiled` record, while a `reconstructed` record's module is bound by the compile identity or by `Answer.outside`. -/
def Contrib.items (c : Contrib) (v : View) (isExported : Bool) : Array (Question × Digest) := Id.run do
  let consts := c.consts.filter (·.view == v)
  let mut out := #[]
  for r in consts do
    for (f, d) in #[(Field.semantic, r.semantic), (.exact, r.exact), (.value, r.value), (.sig, r.sig)] do
      unless d == .absent do out := out.push ({ kind := .const, names := #[r.name], field := f }, d)
    out := out.push ({ kind := .resolve, names := #[r.name] }, Answer.resolve c.module r.kinds)
  for (w, n, _) in c.namespaces do
    if w == v then out := out.push ({ kind := .ns, names := #[n] }, Answer.nsItem isExported)
  for (w, x, y, d) in c.entries do if w == v then out := out.push ({ kind := .entry, names := #[x, y] }, d)
  for (w, x, y, d) in c.scopedEntries do if w == v then out := out.push ({ kind := .scope, names := #[x, y] }, d)
  for (w, x, d) in c.modEntries do
    if w == v then out := out.push ({ kind := .modEntries, names := #[x, c.module] }, d)
  for (w, x, ws, d) in c.index do if w == v then out := out.push ({ kind := .index, names := #[x], words := ws }, d)
  for (w, x, d) in c.instances do if w == v then out := out.push ({ kind := .inst, names := #[x] }, d)
  for (w, x, d) in c.code do if w == v then out := out.push ({ kind := .code, names := #[x] }, d)
  for (w, ws, d) in c.spec do if w == v then out := out.push ({ kind := .spec, words := ws }, d)
  for (w, x, d) in c.whole do if w == v then out := out.push ({ kind := .whole, names := #[x] }, d)
  for (w, t) in c.tokens do if w == v then out := out.push ({ kind := .token, names := #[t] }, Answer.tokenRow)
  for (w, x, y, r, d) in c.grammar do
    if w == v then out := out.push ({ kind := .grammar, names := #[x, y], words := #[r.toUInt64] }, d)
  for (w, x, d) in c.categories do if w == v then out := out.push ({ kind := .category, names := #[x] }, d)
  for (w, x, y, d) in c.keyed do if w == v then out := out.push ({ kind := .keyed, names := #[x, y] }, d)
  let withDigests := consts.filter (·.semantic != .absent)
  unless withDigests.isEmpty do
    out := out.push ({ kind := .allConsts },
      Answer.allConstsItem (withDigests.map fun r => (r.name, r.semantic, r.exact)))
  unless consts.isEmpty do
    out := out.push ({ kind := .allResolved }, Answer.allResolvedItem (consts.map fun r => (r.name, r.kinds)))
  for (w, d) in c.tables do if w == v then out := out.push ({ kind := .tables }, d)
  for (w, d) in c.header do if w == v then out := out.push ({ kind := .header, names := #[c.module] }, d)
  if c.provenance == .compiled then
    if let some d := c.moduleDigest? v then out := out.push ({ kind := .extra, names := #[c.module] }, d)
  return out

/-- C1 row 16 for one contributor, as `runInitAttrForMod` reads its initializers (Compiler/InitAttr.lean:182-191):
the `inits` rows of view `loadedView`, then those of view `irView` that `loadedView` lacks, keeping a row whose
declaration is not `meta` only when `initRuntime` (`Elab.inServer` or the contributor's effective `irPhases` not
`runtime`, :162); `none` when no row remains (R2). -/
def Contrib.initsItem? (c : Contrib) (loadedView irView : View) (initRuntime : Bool) : Option Digest :=
  let rows (v : View) := (c.inits.filter (·.1 == v)).map fun (_, n, f, dn, df, m) => (n, f, dn, df, m)
  let l := rows loadedView
  let i := if irView == loadedView then #[] else
    (rows irView).filter fun r => !l.any fun x => x.1 == r.1 && x.2.1 == r.2.1
  let kept := (l ++ i).filter fun r => initRuntime || r.2.2.2.2
  if kept.isEmpty then none else some (Answer.initsItem kept)

/-- The item view `v` of `c` holds under `q`'s key (`Contrib.items`), if any. -/
def Contrib.item? (c : Contrib) (v : View) (isExported : Bool) (q : Question) : Option Digest :=
  let k := q.itemKey
  ((c.items v isExported).find? (·.1 == k)).map (·.2)

/-- `c` for people (`lake usage dump`): a line per header field, import, output part, sealed reader and view, and a
line per row of every section, each with its view, and per `byCommand` row. -/
def Contrib.dumpLines (c : Contrib) : Array String := Id.run do
  let mut out := #[s!"qcontrib version {Contrib.version}", s!"module {c.module}",
    s!"provenance {if c.provenance == .reconstructed then "reconstructed" else "compiled"}", s!"isModule {c.isModule}",
    s!"isPrelude {c.isPrelude}", s!"sealedRead {c.sealedRead}", s!"sealedInternals {c.sealedInternals}",
    s!"complete {c.complete}"]
  for i in c.imports do out := out.push s!"import {i}"
  for (p, h) in c.outputs do out := out.push s!"output {p} {bytesHex h}"
  for n in c.sealedReaders do out := out.push s!"sealed reader {n}"
  for (v, d) in c.moduleDigest do out := out.push s!"view {v.label} moduleDigest {d.hex}"
  for r in c.consts do
    out := out.push s!"const [{r.view.label}] {r.name} {kindsLabel r.kinds}: semantic {r.semantic.hex}, exact {r.exact.hex}, value {r.value.hex}, sig {r.sig.hex}"
  for (v, n, vis) in c.namespaces do
    out := out.push s!"namespace [{v.label}] {n} {if vis == .public then "public" else "private"}"
  for (v, x, y, d) in c.entries do out := out.push s!"entry [{v.label}] {x} {y}: {d.hex}"
  for (v, x, y, d) in c.scopedEntries do out := out.push s!"scoped [{v.label}] {x} {y}: {d.hex}"
  for (v, x, d) in c.modEntries do out := out.push s!"modEntries [{v.label}] {x}: {d.hex}"
  for (v, x, w, d) in c.index do out := out.push s!"index [{v.label}] {x} {w}: {d.hex}"
  for (v, x, d) in c.instances do out := out.push s!"instances [{v.label}] {x}: {d.hex}"
  for (v, x, d) in c.code do out := out.push s!"code [{v.label}] {x}: {d.hex}"
  for (v, w, d) in c.spec do out := out.push s!"spec [{v.label}] {w}: {d.hex}"
  for (v, x, d) in c.whole do out := out.push s!"whole [{v.label}] {x}: {d.hex}"
  for (v, d) in c.tables do out := out.push s!"tables [{v.label}]: {d.hex}"
  for (v, n, f, dn, df, m) in c.inits do
    out := out.push s!"init [{v.label}] {n} {f}{if m then " (meta)" else ""}: {dn.hex} {df.hex}"
  for (v, d) in c.header do out := out.push s!"header [{v.label}]: {d.hex}"
  for d in c.byCommand do
    for r in d.rows do
      out := out.push s!"command {d.idx} sets [{r.view.label}] section {r.sec.tag} {r.names} {r.words}: {r.value.elim "removed" (·.hex)}"
  for (v, t) in c.tokens do out := out.push s!"token [{v.label}] {repr (tokenKey { kind := .token, names := #[t] })}"
  for (v, x, y, r, d) in c.grammar do out := out.push s!"grammar [{v.label}] {x} {y} {r}: {d.hex}"
  for (v, x, d) in c.categories do out := out.push s!"category [{v.label}] {x}: {d.hex}"
  for (v, x, y, d) in c.keyed do out := out.push s!"keyed [{v.label}] {x} {y}: {d.hex}"
  return out

end Lean.ModuleUsage
