/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Util.ModuleUsage
import all Lean.Util.ModuleUsage
import all Lean.Util.ModuleUsage.Basic  -- for `objDigest`
import all Lean.Environment  -- for the raw readers of the extensions' local states
import all Lean.Namespace
import all Lean.Compiler.IR.CompilerM  -- for `exportIREntries`, the arrays of the module's IR part
import Lean.Compiler.InitAttr
import Lean.Compiler.MetaAttr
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

/-- The `byCommand` deltas of the `consts` and `namespaces` sections of the data views `views`: each constant with the
command that added it (its `semantic` digest in each view the value), each namespace with the command that registered
it. -/
private def commandDeltas (env : Environment) (envs : Array Environment) (views : Array View) (consts : Array ConstRow)
    (namespaces : Array Name) : Array CommandDelta := Id.run do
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
  let lt (a b : DeltaRow) : Bool :=
    a.sec.tag < b.sec.tag || (a.sec.tag == b.sec.tag &&
      (a.view.tag < b.view.tag || (a.view.tag == b.view.tag && Name.quickLt a.names[0]! b.names[0]!)))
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
    byCommand := commandDeltas env inputs.cmdEnvs (datas.map (·.view)) consts namespaces }
  return c.withViews views

/-- `env` carrying the `moduleDigest` of `c`'s data views, which `writeModule` then writes into its `.olean` parts. -/
def setModuleDigests (env : Environment) (c : Contrib) : Environment :=
  let priv := c.moduleDigest? (if env.header.isModule then .private else .plain)
  contribDigestExt.setState env (priv.map (·, c.moduleDigest? .exported))

end Lean.ModuleUsage
