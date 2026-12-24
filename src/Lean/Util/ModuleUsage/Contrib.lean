/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Util.ModuleUsage.Trace
public import Lean.Setup
public section

/-!
A module's contribution record, the `.qcontrib` record (`lean --qcontrib`; C2): what the module's own outputs give
each question's answer, so that Lake answers questions without loading an `.olean`. A function of the module's own
outputs only: its size grows with the module, never with its closure.

Version 1, in `Enc`'s encoding (`Enc.uvar` for counts and ids): the magic `QCTB`; the version; `moduleDigest`
(`Enc.digest`), the digest of every byte after the output binding; the module's name (`Enc.name`); its flag bits
(1 `isModule`, 2 `isPrelude`, 4 `sealedRead`, 8 `sealedInternals`, 16 `complete`); its direct imports in header order,
each its module (`Enc.name`) and flag bits (1 `all`, 2 exported, 4 `meta`); the output binding, each part's name
(`Enc.str`) and SHA-256 (`Enc.bytes`, 32 bytes) in order of name; then the name table (`Enc.nameTable`) and the
sections in the order of `Contrib`'s fields, each sorted by its key, each key once, names as ids: `consts` (level,
name, kinds, the `semantic`, `exact`, `value` and `sig` digests), `namespaces` (level, name, visibility), `entries`
(extension, declaration, digest), `scopedEntries` (extension, namespace, digest), `modEntries` (extension, digest),
`index` (extension, words, digest), `instances` (class, digest), `code` (name, digest), `spec` (two words, digest),
`whole` (extension, digest), `tables` and `inits` (`Enc.opt` of a digest), `header` (a digest), and `byCommand`, per
command that set any key, its index and its rows (section tag, names, words, `Enc.opt` of the new value's digest,
`none` for a removal), in order of index and of row.
-/

namespace Lean.ModuleUsage

/-- A constant as importers at one level see it: its kinds byte, and its digest per field (`Digest.absent` when the
level holds none). -/
structure ConstRow where
  level : LoadLevel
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
  | inits | header
  deriving BEq, Hashable, Inhabited, Repr

def Section.tag : Section → UInt8
  | .consts => 1 | .namespaces => 2 | .entries => 3 | .scopedEntries => 4 | .modEntries => 5 | .index => 6
  | .instances => 7 | .code => 8 | .spec => 9 | .whole => 10 | .tables => 11 | .inits => 12 | .header => 13

def Section.ofTag? : UInt8 → Option Section
  | 1 => some .consts | 2 => some .namespaces | 3 => some .entries | 4 => some .scopedEntries
  | 5 => some .modEntries | 6 => some .index | 7 => some .instances | 8 => some .code | 9 => some .spec
  | 10 => some .whole | 11 => some .tables | 12 => some .inits | 13 => some .header | _ => none

/-- A key a command set in one section, with the new value's digest, `none` when the command removed it (C1 R4: the
local part of an answer is a fold of these). -/
structure DeltaRow where
  sec : Section
  names : Array Name := #[]
  words : Array UInt64 := #[]
  value : Option Digest
  deriving BEq, Inhabited, Repr

/-- The keys one command set, in order of section tag, names and words, each once. -/
structure CommandDelta where
  idx : Nat
  rows : Array DeltaRow
  deriving BEq, Inhabited, Repr

/-- A module's contribution record (C2). Every section is sorted by its key, each key once. The rows of `consts`,
`namespaces`, `entries`, `scopedEntries`, `modEntries`, `instances`, `whole` and `header` carry the level that holds
them (a `module` file's exported view differs from its private one; a non-module file writes `plain` only), and sort
by (level tag, key); an importer is answered from the highest level it loads (`visibleRows`). -/
structure Contrib where
  module : Name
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
  consts : Array ConstRow := #[]
  namespaces : Array (LoadLevel × Name × NsVisibility) := #[]
  /-- Per (extension, declaration): the digest of the module's entries for that declaration. -/
  entries : Array (LoadLevel × Name × Name × Digest) := #[]
  /-- Per (extension, namespace): the digest of the module's scoped entries for that namespace. -/
  scopedEntries : Array (LoadLevel × Name × Name × Digest) := #[]
  /-- Per extension: the digest of the module's entries. -/
  modEntries : Array (LoadLevel × Name × Digest) := #[]
  /-- Per (extension, key words): the digest of the module's entries at that index key. -/
  index : Array (Name × Array UInt64 × Digest) := #[]
  /-- Per class: the digest of the module's instances of it. -/
  instances : Array (LoadLevel × Name × Digest) := #[]
  code : Array (Name × Digest) := #[]
  /-- Per specialization key (two words): the digest of the module's entry. -/
  spec : Array (Array UInt64 × Digest) := #[]
  whole : Array (LoadLevel × Name × Digest) := #[]
  /-- The digest of the module's cross-module compiler tables, less the derived constants of its own declarations;
  `none` when they are empty (C1 R2). -/
  tables : Option Digest := none
  /-- The digest of the code of the module's `[init]` declarations; `none` when it has none. -/
  inits : Option Digest := none
  /-- The digest of the module's header, per level. -/
  header : Array (LoadLevel × Digest) := #[]
  byCommand : Array CommandDelta := #[]
  /-- The digest of the encoded sections (`Contrib.sectionsBytes`), the answer of an `extra` question. -/
  moduleDigest : Digest := Digest.absent
  deriving BEq, Inhabited

def Contrib.version : Nat := 1

def Contrib.magic : ByteArray := "QCTB".toUTF8

/-- The version of a `.qcontrib` record (`recordVersion?`). -/
def Contrib.version? (bytes : ByteArray) : Option Nat := recordVersion? Contrib.magic bytes

/-- Every name the sections refer to. -/
def Contrib.sectionNames (c : Contrib) : Array Name :=
  let ns := c.consts.map (·.name) ++ c.namespaces.map (·.2.1)
  let ns := c.entries.foldl (fun acc (_, x, y, _) => acc.push x |>.push y) ns
  let ns := c.scopedEntries.foldl (fun acc (_, x, y, _) => acc.push x |>.push y) ns
  let ns := ns ++ c.modEntries.map (·.2.1) ++ c.index.map (·.1) ++ c.instances.map (·.2.1) ++ c.code.map (·.1) ++
    c.whole.map (·.2.1)
  c.byCommand.foldl (fun acc d => d.rows.foldl (fun acc r => acc ++ r.names) acc) ns

/-- The bytes `moduleDigest` covers: the name table and the sections. -/
def Contrib.sectionsBytes (c : Contrib) : ByteArray :=
  let names := nameTableOf c.sectionNames
  let ids := nameIds names
  let nid (e : Enc) (n : Name) : Enc := e.uvar ids[n]!
  let e := ({} : Enc).nameTable names
    |>.varray c.consts (fun e r => (nid (e.u8 r.level.tag) r.name).u8 r.kinds |>.digest r.semantic
      |>.digest r.exact |>.digest r.value |>.digest r.sig)
    |>.varray c.namespaces (fun e (l, n, v) => (nid (e.u8 l.tag) n).u8 v.tag)
    |>.varray c.entries (fun e (l, x, y, d) => (nid (nid (e.u8 l.tag) x) y).digest d)
    |>.varray c.scopedEntries (fun e (l, x, y, d) => (nid (nid (e.u8 l.tag) x) y).digest d)
    |>.varray c.modEntries (fun e (l, x, d) => (nid (e.u8 l.tag) x).digest d)
    |>.varray c.index (fun e (x, w, d) => (nid e x).varray w Enc.u64 |>.digest d)
    |>.varray c.instances (fun e (l, x, d) => (nid (e.u8 l.tag) x).digest d)
    |>.varray c.code (fun e (x, d) => (nid e x).digest d)
    |>.varray c.spec (fun e (w, d) => e.varray w Enc.u64 |>.digest d)
    |>.varray c.whole (fun e (l, x, d) => (nid (e.u8 l.tag) x).digest d)
    |>.opt c.tables Enc.digest |>.opt c.inits Enc.digest
    |>.varray c.header (fun e (l, d) => e.u8 l.tag |>.digest d)
    |>.varray c.byCommand fun e d => e.uvar d.idx |>.varray d.rows fun e r =>
      e.u8 r.sec.tag |>.varray r.names nid |>.varray r.words Enc.u64 |>.opt r.value Enc.digest
  e.buf

/-- `c` with its `moduleDigest` computed from its sections. -/
def Contrib.withModuleDigest (c : Contrib) : Contrib :=
  { c with moduleDigest := Digest.ofBytes c.sectionsBytes }

/-- `c` bound to `outputs`, each part's name and SHA-256, put in order of name: the output binding replaced, nothing
else, so `moduleDigest` stays as it is. -/
def Contrib.rebind (c : Contrib) (outputs : Array (String × ByteArray)) : Contrib :=
  { c with outputs := outputs.qsort (·.1 < ·.1) }

/-- The bytes of `c`. Each field is written as given: a record whose sections are not sorted and unique, or whose
`moduleDigest` is not the digest of its sections (`withModuleDigest`), encodes to bytes `decode?` refuses. -/
def Contrib.encode (c : Contrib) : ByteArray :=
  let flags : UInt8 := (if c.isModule then 1 else 0) ||| (if c.isPrelude then 2 else 0) |||
    (if c.sealedRead then 4 else 0) ||| (if c.sealedInternals then 8 else 0) ||| (if c.complete then 16 else 0)
  let e := ((⟨Contrib.magic⟩ : Enc).uvar Contrib.version).digest c.moduleDigest |>.name c.module |>.u8 flags
    |>.varray c.imports (fun e i => e.name i.module |>.u8 ((if i.importAll then 1 else 0) |||
      (if i.isExported then 2 else 0) ||| (if i.isMeta then 4 else 0)))
    |>.varray c.outputs (fun e (p, h) => e.str p |>.bytes h)
  e.buf ++ c.sectionsBytes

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

private def Dec.level : Dec LoadLevel := do
  let t ← Dec.u8
  let some l := LoadLevel.ofTag? t | throw s!"unknown level {t}"
  return l

private def Contrib.decodeM : Dec Contrib := do
  Dec.recordStart Contrib.magic ".qcontrib" Contrib.version
  let moduleDigest ← Dec.digest
  let module ← Dec.name
  let flags ← Dec.u8
  unless flags &&& ~~~31 == 0 do throw s!"unknown flag bits {flags}"
  let mut imports : Array Import := #[]
  for _ in [0:(← Dec.uvar)] do
    let m ← Dec.name
    let b ← Dec.u8
    unless b &&& ~~~7 == 0 do throw s!"the import of {m} has unknown flag bits {b}"
    imports := imports.push
      { module := m, importAll := b &&& 1 != 0, isExported := b &&& 2 != 0, isMeta := b &&& 4 != 0 }
  let outputs ← Dec.sortedRows "the output binding" (fun (a b : String × ByteArray) => compare a.1 b.1) do
    return (← Dec.str, ← Dec.bytesOf 32 "an output's SHA-256")
  let start ← get
  let names ← Dec.nameTable
  let nm (i : Nat) : Name := names[i]!
  let nid := Dec.nameId names.size
  let consts ← Dec.sortedRows "consts"
    (fun (a b : LoadLevel × Nat × UInt8 × Digest × Digest × Digest × Digest) =>
      (compare a.1.tag b.1.tag).then (compare a.2.1 b.2.1)) do
    return (← Dec.level, ← nid, ← Dec.u8, ← Dec.digest, ← Dec.digest, ← Dec.digest, ← Dec.digest)
  let namespaces ← Dec.sortedRows "namespaces"
    (fun (a b : LoadLevel × Nat × NsVisibility) => (compare a.1.tag b.1.tag).then (compare a.2.1 b.2.1)) do
    let l ← Dec.level
    let n ← nid
    let t ← Dec.u8
    let some v := NsVisibility.ofTag? t | throw s!"unknown visibility {t}"
    return (l, n, v)
  let leveledPairs (what : String) : Dec (Array (LoadLevel × Nat × Nat × Digest)) :=
    Dec.sortedRows what
      (fun a b => (compare a.1.tag b.1.tag).then <| (compare a.2.1 b.2.1).then (compare a.2.2.1 b.2.2.1)) do
      return (← Dec.level, ← nid, ← nid, ← Dec.digest)
  let leveledSingles (what : String) : Dec (Array (LoadLevel × Nat × Digest)) :=
    Dec.sortedRows what (fun a b => (compare a.1.tag b.1.tag).then (compare a.2.1 b.2.1)) do
      return (← Dec.level, ← nid, ← Dec.digest)
  let entries ← leveledPairs "entries"
  let scopedEntries ← leveledPairs "scopedEntries"
  let modEntries ← leveledSingles "modEntries"
  let index ← Dec.sortedRows "index"
    (fun (a b : Nat × Array UInt64 × Digest) => (compare a.1 b.1).then (cmpArrays compare a.2.1 b.2.1)) do
    return (← nid, ← Dec.words, ← Dec.digest)
  let instances ← leveledSingles "instances"
  let code ← Dec.sortedRows "code" (fun (a b : Nat × Digest) => compare a.1 b.1) do
    return (← nid, ← Dec.digest)
  let spec ← Dec.sortedRows "spec" (fun (a b : Array UInt64 × Digest) => cmpArrays compare a.1 b.1) do
    let w ← Dec.words
    unless w.size == 2 do throw s!"a spec key has {w.size} words, not 2"
    return (w, ← Dec.digest)
  let whole ← leveledSingles "whole"
  let tables ← Dec.optDigest
  let inits ← Dec.optDigest
  let header ← Dec.sortedRows "header" (fun (a b : LoadLevel × Digest) => compare a.1.tag b.1.tag) do
    return (← Dec.level, ← Dec.digest)
  let mut byCommand : Array CommandDelta := #[]
  for _ in [0:(← Dec.uvar)] do
    let idx ← Dec.uvar
    if let some p := byCommand.back? then
      unless p.idx < idx do throw "byCommand is not in order of command index"
    let rows ← Dec.sortedRows s!"command {idx}'s delta"
      (fun (a b : Section × Array Nat × Array UInt64 × Option Digest) =>
        (compare a.1.tag b.1.tag).then <| (cmpArrays compare a.2.1 b.2.1).then (cmpArrays compare a.2.2.1 b.2.2.1)) do
      let t ← Dec.u8
      let some s := Section.ofTag? t | throw s!"unknown section {t}"
      let n ← Dec.uvar
      let mut ns := #[]
      for _ in [0:n] do ns := ns.push (← nid)
      return (s, ns, ← Dec.words, ← Dec.optDigest)
    if rows.isEmpty then throw s!"command {idx} has an empty delta"
    byCommand := byCommand.push
      { idx, rows := rows.map fun (sec, ns, words, value) => { sec, names := ns.map nm, words, value } }
  Dec.done
  let bytes ← read
  unless Digest.ofBytes (bytes.extract start bytes.size) == moduleDigest do
    throw "the moduleDigest is not the digest of the sections"
  let c : Contrib := {
    module := module, imports := imports, outputs := outputs, moduleDigest := moduleDigest,
    isModule := flags &&& 1 != 0, isPrelude := flags &&& 2 != 0, sealedRead := flags &&& 4 != 0,
    sealedInternals := flags &&& 8 != 0, complete := flags &&& 16 != 0,
    consts := consts.map fun (level, n, kinds, semantic, exact, value, sig) =>
      { level, name := nm n, kinds, semantic, exact, value, sig },
    namespaces := namespaces.map fun (l, n, v) => (l, nm n, v),
    entries := entries.map fun (l, x, y, d) => (l, nm x, nm y, d),
    scopedEntries := scopedEntries.map fun (l, x, y, d) => (l, nm x, nm y, d),
    modEntries := modEntries.map fun (l, x, d) => (l, nm x, d),
    index := index.map fun (x, w, d) => (nm x, w, d),
    instances := instances.map fun (l, x, d) => (l, nm x, d),
    code := code.map fun (x, d) => (nm x, d),
    spec := spec, tables := tables, inits := inits, header := header, byCommand := byCommand,
    whole := whole.map fun (l, x, d) => (l, nm x, d) }
  checkNamesUsed names c.sectionNames
  return c

/-- Reads the bytes `Contrib.encode` writes, refusing any others: another magic or version, a record over 256 MiB, a
`moduleDigest` that is not the digest of the sections, a section out of order or with a key twice, and trailing
bytes. -/
def Contrib.decode? (bytes : ByteArray) : Except String Contrib :=
  Dec.run Contrib.decodeM bytes

/-- Per key, the row of `rows` that an importer loading at `load` sees: the one at the highest level it sees; keys in
the order of their first row. -/
def visibleRows {α κ : Type} [Inhabited α] [BEq κ] [Hashable κ] (load : LoadLevel) (rows : Array α)
    (level : α → LoadLevel) (key : α → κ) : Array α := Id.run do
  let mut at? : Std.HashMap κ Nat := {}
  let mut out : Array α := #[]
  for r in rows do
    unless load.sees (level r) do continue
    match at?[key r]? with
    | some i => if (level out[i]!).rank < (level r).rank then out := out.set! i r
    | none =>
      at? := at?.insert (key r) out.size
      out := out.push r
  return out

/-- Each question `c` holds an item under for an importer that loads it at `load`, with the item: what `c` gives the
answer of each question that `Question.combine` answers (C1, R2: a module with no item under a key gives nothing). A
constant gives its four `const` fields and its `resolve` item (`Answer.resolve` of this module and its kinds);
`allConsts` and `allResolved` items cover every constant it shows at `load`, in `Name.quickLt` order. -/
def Contrib.items (c : Contrib) (load : LoadLevel) : Array (Question × Digest) := Id.run do
  let consts := visibleRows load c.consts (·.level) (·.name) |>.qsort fun a b => Name.quickLt a.name b.name
  let mut out := #[]
  for r in consts do
    for (f, d) in #[(Field.semantic, r.semantic), (.exact, r.exact), (.value, r.value), (.sig, r.sig)] do
      out := out.push ({ kind := .const, names := #[r.name], field := f }, d)
    out := out.push ({ kind := .resolve, names := #[r.name] }, Answer.resolve c.module r.kinds)
  for (_, n, v) in visibleRows load c.namespaces (·.1) (·.2.1) do
    out := out.push ({ kind := .ns, names := #[n] }, Answer.visibility v)
  for (_, x, y, d) in visibleRows load c.entries (·.1) (fun (_, x, y, _) => (x, y)) do
    out := out.push ({ kind := .entry, names := #[x, y] }, d)
  for (_, x, y, d) in visibleRows load c.scopedEntries (·.1) (fun (_, x, y, _) => (x, y)) do
    out := out.push ({ kind := .scope, names := #[x, y] }, d)
  for (_, x, d) in visibleRows load c.modEntries (·.1) (·.2.1) do
    out := out.push ({ kind := .modEntries, names := #[x, c.module] }, d)
  for (x, w, d) in c.index do out := out.push ({ kind := .index, names := #[x], words := w }, d)
  for (_, x, d) in visibleRows load c.instances (·.1) (·.2.1) do
    out := out.push ({ kind := .inst, names := #[x] }, d)
  for (x, d) in c.code do out := out.push ({ kind := .code, names := #[x] }, d)
  for (w, d) in c.spec do out := out.push ({ kind := .spec, words := w }, d)
  for (_, x, d) in visibleRows load c.whole (·.1) (·.2.1) do
    out := out.push ({ kind := .whole, names := #[x] }, d)
  unless consts.isEmpty do
    out := out.push ({ kind := .allConsts }, Answer.tagged "allConsts" (·.varray consts fun e r =>
      e.name r.name |>.digest r.semantic |>.digest r.exact))
    out := out.push ({ kind := .allResolved }, Answer.tagged "allResolved" (·.varray consts fun e r =>
      e.name r.name |>.u8 r.kinds))
  if let some d := c.tables then out := out.push ({ kind := .tables }, d)
  if let some d := c.inits then out := out.push ({ kind := .inits }, d)
  for (_, d) in visibleRows load c.header (·.1) (fun _ => ()) do
    out := out.push ({ kind := .header, names := #[c.module] }, d)
  out := out.push ({ kind := .extra, names := #[c.module] }, c.moduleDigest)
  return out

/-- The item `c` holds under `q`'s key for an importer that loads it at `load` (`Contrib.items`), if any. -/
def Contrib.item? (c : Contrib) (load : LoadLevel) (q : Question) : Option Digest :=
  ((c.items load).find? (·.1 == q)).map (·.2)

/-- What `c` contributes when it is loaded with IR only (`ClosureEntry.hasData` false, reached through `meta`
imports): the items of its compiled code and its initializers, nothing of its `.olean` data. -/
def Contrib.irItems (c : Contrib) : Array (Question × Digest) :=
  let code := c.code.map fun (x, d) => (({ kind := .code, names := #[x] } : Question), d)
  match c.inits with
  | some d => code.push ({ kind := .inits }, d)
  | none => code

end Lean.ModuleUsage
