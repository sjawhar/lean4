/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Util.ModuleUsage
public import Lean.Util.ModuleUsage.IndexWriter
import all Lean.Util.ModuleUsage
import all Lean.Util.ModuleUsage.Basic  -- for `objDigest`
import all Lean.Environment  -- for the raw readers of the extensions' local states
import all Lean.Namespace
import all Lean.Compiler.IR.CompilerM  -- for `exportIREntries`, the arrays of the module's IR part
import Lean.Compiler.InitAttr
import all Lean.Compiler.MetaAttr  -- for `metaExt`, whose entries mark a toolchain module's `meta` declarations
import all Lean.Compiler.LCNF.Specialize  -- for `specCacheExt`'s name
import Lean.ConstTrie
public section

/-!
The writer of a module's contribution record (`.qcontrib`, C2): what the module's own outputs give each question's
answer, one complete row set per view (R6). Every row is read from the digests `setLocalDigests` stored for the
module's `.olean` and from the arrays its parts export, the values its importers read from those parts
(`Lean.ModuleUsage.writeTrace`), so that an importer's compile and Lake, which reads this record, compute each item with
one definition (`constItem`, `Contrib.items`). No read here is recorded: the writer reads the module's own state raw.
-/

namespace Lean.ModuleUsage

/-- The `moduleDigest` of each data view of the module's contribution record (`plain`, or `exported` and `private`),
which its `.olean` carries for importers' `extra` questions (C1 row 17): the record itself is written after the
`.olean`, whose SHA-256 its output binding holds. The private part carries the private (or plain) view's, the exported
and server parts the exported view's. -/
private builtin_initialize contribDigestExt : PersistentEnvExtension Digest Digest (Option (Digest × Option Digest)) ←
  registerPersistentEnvExtensionWithPolicy
    (usagePolicy := { stateImports := false, moduleEntries := false, pureImport := some true }) {
    mkInitial := pure none
    addImportedFn := fun _ => pure none
    addEntryFn := fun s _ => s
    exportEntriesFnEx := fun _ s =>
      let e := (s.bind (·.2)).elim #[] (#[·])
      { exported := e, server := e, «private» := (s.map (·.1)).toArray }
    asyncMode := .mainOnly
  }

/-- Imported module `i`'s `moduleDigest` in the view the current module loaded it at, from its `.olean`; `none` if it
carries none. -/
private def importedModuleDigest? (env : Environment) (i : ModuleIdx) : Option Digest :=
  (contribDigestExt.getModuleEntriesRaw env i)[0]?

/-- The `const` items of the name `n` that a module provides, given its digests by node name (`digestAt`) and its
exact rows (`exactAt`, `ImportReadDigests.ownTheorems`): the `semantic` digest of the node that covers `n` (`ownerOf`),
and the `exact` digest, which adds that node's exact row (`kernelReadDigest`); `none` when the module has no digest for
the node. The `value` field is the `semantic` digest, which covers the value. The compile's writer and the
contribution writer both call it. -/
def constItem (digestAt exactAt : Name → Option Digest) (n : Name) : Option (Digest × Digest) := do
  let owner := ownerOf (fun c => (digestAt c).isSome) n
  let sem ← digestAt owner
  return (sem, kernelReadDigest sem (exactAt owner))

/-- The digest `tableDigestM` gives a module with no entry in any cross-module table: such a view contributes nothing
to `tables` (C1 R2). -/
def emptyTablesDigest : Digest :=
  let noEntries : TableEntries := {
    csimp := #[], insts := #[], reds := #[], classes := #[], passes := #[], folders := #[], hints := #[]
    matchers := #[], metas := #[] }
  Id.run <| tableDigestM noEntries #[] (fun _ => none) (fun _ => pure none)

/-- A view's `tables` item from its `TableRecord`: `none` when its tables hold no entry (R2). -/
def tablesItem? (r : TableRecord) : Option Digest :=
  if r.digest == emptyTablesDigest then none else some r.digest

/-- The digest of a value an extension array holds, as the usage digests take it (`objDigest`); the unvouched marker
when it holds a reference. A read through this records nothing: only the usage writers call it. -/
private def valueDigest {α : Type} (a : α) : Digest :=
  (objDigest a).getD unvouchedDigest

/-- The `inits` rows of a data view: each `[init]` declaration of `entries` (declaration, initializer) with the digests
of both (`digestAt`, absent where there is none) and whether it is `meta` (`isMeta`), in order of declaration. -/
def initRows (entries : Array (Name × Name)) (digestAt : Name → Option Digest) (isMeta : Name → Bool) :
    Array (Name × Name × Digest × Digest × Bool) :=
  (entries.qsort (Name.quickLt ·.1 ·.1)).map fun (n, f) =>
    (n, f, (digestAt n).getD .absent, (digestAt f).getD .absent, isMeta n)

/-- What `Contrib.ofEnvironment` takes beside the environment. -/
structure ContribInputs where
  /-- Whether the module's header says `prelude`. -/
  isPrelude : Bool
  /-- Whether the compile writes the module's IR parts (`writeModule`'s `writeIR`), which a `module` file's `ir` view
  describes. -/
  writeIR : Bool := true
  /-- The environment each command started from, in command order: a command's `byCommand` delta is what the next
  command's environment (or `env`, for the last) holds that its own does not. -/
  cmdEnvs : Array Environment := #[]
  /-- Whether the compile recorded every read (its recorder heap was reserved). -/
  recorded : Bool := true
  /-- The indexed extensions whose exported entries the `index` rows describe (`IndexWriter.current`). -/
  index : IndexWriter := {}

/-- The level of a module's `.olean` that view `v` describes. -/
private def View.level : View → OLeanLevel
  | .exported => .exported
  | _ => .private

/-- The `index` rows of view `v` (C2, S5a): each exported entry of each indexed extension of `w`, at its place in the
view's export array (`seq`, the array `entriesOf` gives), as its family writes it (`IndexFamily.rows`), with the object
digests of what its entry digest and eq digest cover. Sorted by (extension, seq). -/
private def indexRowsOf (w : IndexWriter) (v : View) (entriesOf : Name → Array EnvExtensionEntry) :
    Array IndexRow := Id.run do
  let mut out := #[]
  for (ext, t) in w.targets.toArray.qsort (Name.quickLt ·.1 ·.1) do
    let es := entriesOf ext
    for h : seq in [0:es.size] do
      for d in t.fam.rows es[seq] do
        let row : IndexRow :=
          { view := v, ext, seq, kind := d.kind, names := d.names, words := d.words, digest := valueDigest d.target
            eq := (d.eq?.map valueDigest).getD .absent }
        out := out.push row
  return out

/-- `xs ++ ys`, two arrays sorted by `Name.quickLt`, sorted and with each name once. -/
private def mergeNames (xs ys : Array Name) : Array Name :=
  (xs ++ ys).qsort Name.quickLt |>.eraseReps

private def findRow (rows : Array (Name × Digest)) (n : Name) : Option Digest :=
  (rows.binSearch (n, default) nameDigestLt).map (·.2)

/-- The `consts` rows of view `view`, whose digests are `own` (sorted by name), exact rows `theorems` (sorted by name)
and provides `provides`. -/
private def constRows (view : View) (own theorems : Array (Name × Digest)) (provides : Array Name × Array Name) :
    Array ConstRow :=
  (mergeNames provides.1 provides.2).map fun n =>
    let (semantic, exact) := (constItem (findRow own) (findRow theorems) n).getD (.absent, .absent)
    { view, name := n, kinds := kindsIn provides.1 provides.2 n, semantic, exact, value := semantic }

/-- The index of the first command whose resulting environment satisfies `has`, which holds from that command on, or
the last command's when none does: the command that added what `has` tests. `envs` are the environments the commands
started from; the last command ends with `final`. -/
private def addedBy (envs : Array Environment) (final : Environment) (has : Environment → Bool) : Nat := Id.run do
  let after (k : Nat) : Environment := envs[k + 1]?.getD final
  let mut lo := 0
  let mut hi := envs.size - 1
  while lo < hi do
    let mid := (lo + hi) / 2
    if has (after mid) then hi := mid else lo := mid + 1
  return lo

/-- The module's local namespaces (`namespacesExt`'s own entries), sorted. -/
private def localNamespaces (env : Environment) : Array Name :=
  ((namespacesExt.getStateRaw env).map₂.foldl (fun acc n _ => acc.push n) #[]).qsort Name.quickLt

/-- The `byCommand` deltas of the `consts`, `namespaces` and `index` sections of the data views `views`: each constant
with the command that added it (its `semantic` digest in each view the value), each namespace with the command that
registered it, each `index` row with the command after which its extension's export array first holds its place
(`seq`; an export array lists a module's entries in the order they were added), the row's digest the value. -/
private def commandDeltas (env : Environment) (envs : Array Environment) (views : Array View) (consts : Array ConstRow)
    (namespaces : Array Name) (index : IndexWriter) (indexRows : Array IndexRow) : Array CommandDelta := Id.run do
  if envs.isEmpty then return #[]
  let mut rows : Std.HashMap Nat (Array DeltaRow) := {}
  let mut addedAt : Std.HashMap Name Nat := {}
  for r in consts do
    let k ← match addedAt[r.name]? with
      | some k => pure k
      | none => pure <| addedBy envs env fun e =>
          let cs := e.checked.get.constants
          cs.contains (ownerOf cs.contains r.name)
    addedAt := addedAt.insert r.name k
    rows := rows.alter k fun rs? =>
      some ((rs?.getD #[]).push { sec := .consts, view := r.view, names := #[r.name], value := some r.semantic })
  for n in namespaces do
    let k := addedBy envs env fun e => (namespacesExt.getStateRaw e).map₂.contains n
    for v in views do
      rows := rows.alter k fun rs? =>
        some ((rs?.getD #[]).push { sec := .namespaces, view := v, names := #[n], value := some (Answer.nsItem true) })
  let mut counts : Std.HashMap (Name × UInt8) (Array Nat) := {}
  for r in indexRows do
    let some t := index.targets[r.ext]? | continue
    let cs ← match counts[(r.ext, r.view.tag)]? with
      | some cs => pure cs
      | none => pure <| (Array.range envs.size).map fun k =>
          ((t.ext.exportedEntriesForOutput (envs[k + 1]?.getD env)).get r.view.level).size
    counts := counts.insert (r.ext, r.view.tag) cs
    let k := (cs.findIdx? (r.seq < ·)).getD (envs.size - 1)
    rows := rows.alter k fun rs? =>
      let row : DeltaRow :=
        { sec := .index, view := r.view, names := #[r.ext], words := #[r.seq.toUInt64], value := some r.digest }
      some ((rs?.getD #[]).push row)
  let lt (a b : DeltaRow) : Bool :=
    a.sec.tag < b.sec.tag || (a.sec.tag == b.sec.tag &&
      (a.view.tag < b.view.tag || (a.view.tag == b.view.tag && (Name.quickLt a.names[0]! b.names[0]! ||
        (a.names[0]! == b.names[0]! && cmpArrays compare a.words b.words == .lt)))))
  return (rows.toArray.qsort (·.1 < ·.1)).map fun (idx, rs) => { idx, rows := rs.qsort lt }

/-- The local data a data view of the module is computed from. -/
private structure ViewData where
  view : View
  own : Array (Name × Digest)
  provides : Array Name × Array Name
  reads : OwnReadDigests
  record : TableRecord
  specKeys : Array (Digest × Name)
  inits : Array (Name × Name)

/-- The rows of data view `d`. -/
private def viewRows (env : Environment) (d : ViewData) (namespaces : Array Name) : Contrib := Id.run do
  let v := d.view
  let ownMap : Std.HashMap Name Digest := d.own.foldl (fun m (n, x) => m.insert n x) {}
  return {
    module := env.mainModule, isModule := env.header.isModule, isPrelude := false, imports := #[], outputs := #[]
    consts := constRows v d.own d.reads.ownTheorems d.provides
    namespaces := namespaces.map (v, ·, .public)
    entries := d.reads.extDecls.map fun (x, y, h) => (v, x, y, h)
    scopedEntries := d.reads.extScopes.map fun (x, y, h) => (v, x, y, h)
    modEntries := d.reads.extMods.map fun (x, h) => (v, x, h)
    instances := (d.reads.extInsts.qsort nameDigestLt).map fun (x, h) => (v, x, h)
    spec := (d.specKeys.map fun (k, n) => (v, #[k.hi, k.lo], Answer.specItem n))
      |>.qsort fun a b => cmpArrays compare a.2.1 b.2.1 == .lt
    whole := d.reads.extMods.map fun (x, h) => (v, x, h)
    tables := (tablesItem? d.record).toArray.map (v, ·)
    inits := (initRows d.inits (ownMap[·]?) (isMarkedMeta env)).map fun (n, f, dn, df, m) => (v, n, f, dn, df, m)
    header := #[(v, d.reads.headerDigest)] }

/-- The rows of the `ir` view of a `module` file: the module-entry and extension-state rows of the arrays its last IR
part exports (`exportIREntries`), and its `[init]` declarations there with the digests of their IR declarations. -/
private def irRows (env : Environment) : Contrib := Id.run do
  let arrays := exportIREntries env
  let rows := (arrays.filter (!·.2.isEmpty)).map (fun (x, es) => (View.ir, x, valueDigest es))
    |>.qsort fun a b => Name.quickLt a.2.1 b.2.1
  let decls := (PersistentEnvExtension.getStateRaw IR.declMapExt env).2
  let irDigest (n : Name) : Option Digest := if n.isAnonymous then none else (decls.find? n).map valueDigest
  let inits : Array (Name × Name) := (regularInitAttr.ext.exportEntriesFn env (regularInitAttr.ext.getStateRaw env)).private
  return {
    module := env.mainModule, isModule := true, isPrelude := false, imports := #[], outputs := #[]
    modEntries := rows, whole := rows
    inits := (initRows inits irDigest (isMarkedMeta env)).map fun (n, f, dn, df, m) => (.ir, n, f, dn, df, m) }

/-- The current module's `[init]` entries as its `.olean` exports them at `level`: what the initializer runner of an
importer reads (`runInitAttrForMod`). -/
private def ownInits (env : Environment) (level : OLeanLevel) : Array (Name × Name) :=
  (regularInitAttr.ext.exportedEntriesRaw env).get level

/-- The contribution record of the current module, whose `.olean` is written from `env` after `setLocalDigests`,
without its output binding and seal status (`Contrib.rebind`, then the caller's): its views (`plain`, or `exported` and
`private`, and `ir` for a `module` file that writes IR parts) with their rows and `moduleDigest`. Without the digests
`setLocalDigests` stores, it holds no view and is not `complete`. -/
private def Contrib.ofEnvironment (env : Environment) (inputs : ContribInputs) : Contrib := Id.run do
  let header : Contrib := {
    module := env.mainModule, isModule := env.header.isModule, isPrelude := inputs.isPrelude
    imports := env.header.imports, outputs := #[]
    sealedInternals := sealedDataReaders.any (·.1 == env.mainModule), complete := false }
  let st := ext.getStateRaw (asyncMode := .mainOnly) env
  let some (own, _) := st.localDigests? | return header
  let some (provides, providesE?) := providesExt.getStateRaw env | return header
  let some (reads, readsE?) := extDigestsExt.getStateRaw env | return header
  let some (record, recordE?) := tableExt.getStateRaw env | return header
  let priv : ViewData := {
    view := if env.header.isModule then .private else .plain, own, provides, reads, record
    specKeys := ownSpecKeys env, inits := ownInits env .private }
  let mut datas := #[priv]
  if env.header.isModule then
    let some (ownE, _) := st.localExported? | return header
    let (some pE, some rE, some tE) := (providesE?, readsE?, recordE?) | return header
    let exported : ViewData := {
      view := .exported, own := ownE, provides := pE, reads := rE, record := tE
      specKeys := exportedSpecKeys env, inits := ownInits env .exported }
    datas := #[exported, priv]
  let namespaces := localNamespaces env
  let parts := datas.map (viewRows env · namespaces) ++
    (if env.header.isModule && inputs.writeIR then #[irRows env] else #[])
  let views := datas.map (·.view) ++ (if env.header.isModule && inputs.writeIR then #[View.ir] else #[])
  let consts := parts.foldl (· ++ ·.consts) #[]
  let index := datas.foldl (init := #[]) fun acc d => acc ++ indexRowsOf inputs.index d.view fun ext =>
    ((inputs.index.targets[ext]?).map fun t => (t.ext.exportedEntriesForOutput env).get d.view.level).getD #[]
  let c : Contrib := { header with
    complete := inputs.recorded
    consts
    namespaces := parts.foldl (· ++ ·.namespaces) #[]
    entries := parts.foldl (· ++ ·.entries) #[]
    scopedEntries := parts.foldl (· ++ ·.scopedEntries) #[]
    modEntries := parts.foldl (· ++ ·.modEntries) #[]
    instances := parts.foldl (· ++ ·.instances) #[]
    spec := parts.foldl (· ++ ·.spec) #[]
    whole := parts.foldl (· ++ ·.whole) #[]
    tables := parts.foldl (· ++ ·.tables) #[]
    inits := parts.foldl (· ++ ·.inits) #[]
    header := parts.foldl (· ++ ·.header) #[]
    index
    byCommand := commandDeltas env inputs.cmdEnvs (datas.map (·.view)) consts namespaces inputs.index index }
  return c.withViews views

/-- `env` carrying the `moduleDigest` of `c`'s data views, which `writeModule` then writes into its `.olean` parts. -/
def setModuleDigests (env : Environment) (c : Contrib) : Environment :=
  let priv := c.moduleDigest? (if env.header.isModule then .private else .plain)
  contribDigestExt.setState env (priv.map (·, c.moduleDigest? .exported))

/-! ## A toolchain module's items (C1 R2)

Stage 0's `lean` compiles the toolchain's modules, so their `.olean` files carry no usage digests. A toolchain module's
items are functions of its own written data, with no Merkle edge: each constant's `localHash`, each entry array's object
digest. The toolchain build's readback of the module's parts (`Contrib.ofOwnData`, C3 step 4) and an importer's trace
writer over the data it loaded both compute them with these functions, so that Lake's self-check compares like with like
(D8). Inside the compiler's identity (`isCompilerModule`) `compilerDigest` binds every byte of that data; outside it every
answer mixes `Answer.outside`, so the rows that depend on an extension's usage policy (`OwnData.keyed`), which a process
knows only for the extensions it registered, are only those of a compiler module, whose extensions the toolchain binary
registers in every process. -/

/-- One view of a toolchain module's written data: as an importer loaded it, or as the toolchain build read it back from
its parts. -/
structure OwnData where
  module : Name
  view : View
  isModule : Bool
  imports : Array Import
  /-- The view's kernel constants and compiled names, in the order its data lists them. -/
  constNames : Array Name
  extraConstNames : Array Name
  /-- The view's kernel constant named `n`. -/
  find? : Name → Option ConstantInfo
  /-- Whether the view lists `n` among its compiled names. -/
  isExtra : Name → Bool
  /-- The view's entries of the extension named `e`, empty when it has none. -/
  entriesOf : Name → Array EnvExtensionEntry
  /-- The persistent extension named `e` that this process registered, for its usage policy. -/
  ext? : Name → Option (PersistentEnvExtension EnvExtensionEntry EnvExtensionEntry EnvExtensionState)

/-- `OwnData` of view `view` of module `module` from one part's data: a data part, or the last IR part for `ir`. -/
def OwnData.ofModuleData (module : Name) (view : View) (d : ModuleData)
    (ext? : Name → Option (PersistentEnvExtension EnvExtensionEntry EnvExtensionEntry EnvExtensionState)) : OwnData :=
  let entries : NameMap (Array EnvExtensionEntry) := d.entries.foldl (fun m (n, es) => m.insert n es) {}
  let extra : NameHashSet := d.extraConstNames.foldl (·.insert ·) {}
  { module, view, isModule := d.isModule, imports := d.imports, constNames := d.constNames
    extraConstNames := d.extraConstNames, find? := d.constTrie.find?, isExtra := extra.contains
    entriesOf := fun e => (entries.find? e).getD #[], ext? }

namespace OwnData

/-- Whether the view gives the rows that depend on an extension's usage policy: a compiler module's. -/
def keyed (d : OwnData) : Bool := isCompilerModule d.module

/-- The item of each `const` field of `n` but `sig`: the `localHash` of the view's kernel constant that covers `n`
(`ownerOf`); `none` when the view has none. -/
def constItem (d : OwnData) (n : Name) : Option Digest :=
  let owner := ownerOf (fun c => (d.find? c).isSome) n
  (d.find? owner).map localHash

/-- The kind bits under which the view lists `n` (`kernelKind`, `extraKind`). -/
def kinds (d : OwnData) (n : Name) : UInt8 :=
  (if (d.find? n).isSome then kernelKind else 0) ||| (if d.isExtra n then extraKind else 0)

/-- The view's `header` item: whether it is a `module` file, its imports with their flags, its kernel constants and its
compiled names. -/
def headerItem (d : OwnData) : Digest :=
  (({} : Enc).str "ownHeader" |>.bool d.isModule |>.array d.imports (fun e imp =>
    e.name imp.module |>.bool imp.importAll |>.bool imp.isExported |>.bool imp.isMeta)
    |>.array d.constNames Enc.name |>.array d.extraConstNames Enc.name).finish

/-- The namespaces the view registers (`namespacesExt`'s entries), sorted, each once. -/
def namespaces (d : OwnData) : Array Name :=
  if d.view == .ir then #[] else
  let ns : Array Name := unsafe unsafeCast (d.entriesOf namespacesExt.name)
  ns.qsort Name.quickLt |>.eraseReps

/-- The specialization-cache keys of the view's entries (`specKeysOf`), sorted by key. -/
def specKeys (d : OwnData) : Array (Digest × Name) :=
  if d.view == .ir then #[] else
  let es : Array Compiler.LCNF.Specialize.CacheEntry :=
    unsafe unsafeCast (d.entriesOf (PersistentEnvExtension.name Compiler.LCNF.Specialize.specCacheExt))
  (specKeysOf (es.map fun e => (e.key, e.declName))).qsort (·.1.lt ·.1)

/-- The `entry` item of extension `ext` and key `decl`: the digest of the view's entries under `decl` (a declaration of
a declaration-keyed extension, or a stored key of a keyed-entries one), as a workspace module's record digests them
(`ownReadDigestsAt`). -/
private def entryItem (d : OwnData) (ext decl : Name) : Option Digest := do
  guard (d.keyed && d.view != .ir)
  let x ← d.ext? ext
  guard (x.usagePolicy.declKeyed || x.usagePolicy.keyedEntries)
  let key ← x.entryKey?
  let group := (d.entriesOf ext).filter (key · == decl)
  if group.isEmpty then none else some (entryDigest (keyedEntriesValue group))

/-- Every `entry` row of extension `ext` (`entryItem` of each declaration it has entries for), sorted by declaration. -/
private def entryRows (d : OwnData) (ext : Name) : Array (Name × Digest) := Id.run do
  unless d.keyed && d.view != .ir do return #[]
  let some x := d.ext? ext | return #[]
  unless x.usagePolicy.declKeyed || x.usagePolicy.keyedEntries do return #[]
  let some key := x.entryKey? | return #[]
  let (indices, groups) := keyedGroups (d.entriesOf ext) fun e => some (key e)
  let rows := indices.foldl (init := #[]) fun acc n i => acc.push (n, entryDigest (keyedEntriesValue groups[i]!))
  return rows.qsort (Name.quickLt ·.1 ·.1)

/-- Every `scope` row of extension `ext`: per namespace, the digest of the view's entries keyed by it, as a workspace
module's record digests them (`ownReadDigestsAt`); sorted by namespace, each once. -/
private def scopeRows (d : OwnData) (ext : Name) : Array (Name × Digest) := Id.run do
  unless d.keyed && d.view != .ir do return #[]
  let some x := d.ext? ext | return #[]
  let p := x.usagePolicy
  let es := d.entriesOf ext
  unless p.moduleEntries && !es.isEmpty do return #[]
  let mut out : Array (Name × Digest) := #[]
  if p.namespaceKeyed then
    if let some key := x.entryKey? then
      let (indices, groups) := keyedGroups es fun e => some (key e)
      out := indices.foldl (init := out) fun acc ns i => acc.push (ns, entryDigest (keyedEntriesValue groups[i]!))
  if p.scoped then
    for (ns, g) in scopeGroups es do
      unless out.any (·.1 == ns) do out := out.push (ns, valueDigest g)
  return out.qsort (Name.quickLt ·.1 ·.1)

/-- The `modEntries` (and `whole`) item of extension `ext`: the object digest of the view's entries. -/
private def modEntriesItem (d : OwnData) (ext : Name) : Option Digest := do
  guard d.keyed
  let x ← d.ext? ext
  guard x.usagePolicy.moduleEntries
  let es := d.entriesOf ext
  if es.isEmpty then none else some (valueDigest es)

private unsafe def instanceGroupsUnsafe (es : Array EnvExtensionEntry) : Array (Name × NonScalar) :=
  let es : Array (ScopedEnvExtension.Entry Meta.InstanceEntry) := unsafeCast es
  let (indices, groups) := keyedGroups es fun
    | .global a | .scoped _ a => if let some (Meta.DiscrTree.Key.const cls _) := a.keys[0]? then some cls else none
  indices.foldl (init := #[]) fun rows cls i => rows.push (cls, unsafeCast groups[i]!)

/-- The view's instance entries grouped by class (the first key of each), each group in entry order. -/
@[implemented_by instanceGroupsUnsafe]
private opaque instanceGroups (es : Array EnvExtensionEntry) : Array (Name × NonScalar)

/-- Every `inst` row: per class, the digest of the view's instances of it; sorted by class. -/
private def instRows (d : OwnData) : Array (Name × Digest) :=
  if !d.keyed || d.view == .ir then #[] else
  (instanceGroups (d.entriesOf Meta.instanceExtension.ext.name)).map (fun (cls, g) => (cls, valueDigest g))
    |>.qsort (Name.quickLt ·.1 ·.1)

/-- The `tables` item: the object digests of the view's entries in the cross-module compiler tables
(`digestedCrossTables`), in that order; `none` when it has none (R2); the unvouched marker when an array holds a
reference (`Answer.anyUnvouched`). -/
private def tablesItem (d : OwnData) : Option Digest :=
  if !d.keyed || d.view == .ir then none else
  let arrays := digestedCrossTables.toArray.map d.entriesOf
  if arrays.all (·.isEmpty) then none else
  let digests := arrays.map valueDigest
  if Answer.anyUnvouched digests then some unvouchedDigest else
    some <| Answer.tagged "ownTables" (·.varray digests fun e d => e.digest d)

/-- The `inits` rows (`initRows`): each `[init]` declaration of the view with its initializer, their `const` items (in
the `ir` view the object digests of their IR declarations) and whether the view marks the declaration `meta`. -/
private def initRowsOwn (d : OwnData) : Array (Name × Name × Digest × Digest × Bool) :=
  if !d.keyed then #[] else
  let entries : Array (Name × Name) := unsafe unsafeCast (d.entriesOf regularInitAttr.ext.name)
  if entries.isEmpty then #[] else
  let metas : Array Name := unsafe unsafeCast (d.entriesOf (PersistentEnvExtension.name metaExt))
  let digestAt : Name → Option Digest :=
    if d.view == .ir then
      let decls : Array IR.Decl := unsafe unsafeCast (d.entriesOf (PersistentEnvExtension.name IR.declMapExt))
      fun n => if n.isAnonymous then none else (decls.find? (·.name == n)).map valueDigest
    else d.constItem
  initRows entries digestAt metas.contains

/-- Those of the extensions `names` the view holds entries of, sorted, each once. -/
private def extNames (d : OwnData) (names : Array Name) : Array Name :=
  (names.filter fun n => !(d.entriesOf n).isEmpty).qsort Name.quickLt |>.eraseReps

end OwnData

/-- The rows of one view of a toolchain module (`OwnData`); `extNames` are the extensions its parts hold entries of. -/
private def ownRows (d : OwnData) (extNames : Array Name) : Contrib := Id.run do
  let v := d.view
  let names := mergeNames (d.constNames.qsort Name.quickLt) (d.extraConstNames.qsort Name.quickLt)
  let mut entries : Array (View × Name × Name × Digest) := #[]
  let mut scopes : Array (View × Name × Name × Digest) := #[]
  let mut mods : Array (View × Name × Digest) := #[]
  for x in d.extNames extNames do
    entries := entries ++ (d.entryRows x).map fun (n, h) => (v, x, n, h)
    scopes := scopes ++ (d.scopeRows x).map fun (ns, h) => (v, x, ns, h)
    if let some h := d.modEntriesItem x then mods := mods.push (v, x, h)
  return {
    module := d.module, isModule := d.isModule, isPrelude := false, imports := #[], outputs := #[]
    consts := names.map fun n =>
      let item := (d.constItem n).getD .absent
      { view := v, name := n, kinds := d.kinds n, semantic := item, exact := item, value := item }
    namespaces := d.namespaces.map (v, ·, .public)
    entries, scopedEntries := scopes, modEntries := mods, whole := mods
    instances := d.instRows.map fun (cls, h) => (v, cls, h)
    spec := d.specKeys.map fun (k, n) => (v, #[k.hi, k.lo], Answer.specItem n)
    tables := (d.tablesItem.map (v, ·)).toArray
    inits := d.initRowsOwn.map fun (n, f, dn, df, m) => (v, n, f, dn, df, m)
    header := if v == .ir then #[] else #[(v, d.headerItem)] }

/-- The `reconstructed` contribution record of a toolchain module (C3 step 4) from its views' data (`OwnData`, in any
order) and the header Lean's parser gives its source (`isModule`, `isPrelude`, `imports`): every row from the shared
item functions, no `byCommand`, no seal names, and no output binding (`Contrib.rebind`); `extNames` are the extensions
its parts hold entries of, `index` the indexed extensions whose entries its `index` rows describe. -/
private def Contrib.ofOwnData (module : Name) (isModule isPrelude : Bool) (imports : Array Import)
    (views : Array OwnData) (extNames : Array Name) (index : IndexWriter) : Contrib := Id.run do
  let views := views.qsort (·.view.tag < ·.view.tag)
  let parts := views.map (ownRows · extNames)
  let c : Contrib := {
    module, provenance := .reconstructed, isModule, isPrelude, imports, outputs := #[]
    sealedInternals := sealedDataReaders.any (·.1 == module)
    consts := parts.foldl (· ++ ·.consts) #[]
    namespaces := parts.foldl (· ++ ·.namespaces) #[]
    entries := parts.foldl (· ++ ·.entries) #[]
    scopedEntries := parts.foldl (· ++ ·.scopedEntries) #[]
    modEntries := parts.foldl (· ++ ·.modEntries) #[]
    instances := parts.foldl (· ++ ·.instances) #[]
    spec := parts.foldl (· ++ ·.spec) #[]
    whole := parts.foldl (· ++ ·.whole) #[]
    tables := parts.foldl (· ++ ·.tables) #[]
    inits := parts.foldl (· ++ ·.inits) #[]
    header := parts.foldl (· ++ ·.header) #[]
    index := views.foldl (init := #[]) fun acc d =>
      if d.view == .ir then acc else acc ++ indexRowsOf index d.view d.entriesOf }
  return c.withViews (views.map (·.view))

end Lean.ModuleUsage
