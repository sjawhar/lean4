/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Util.SCC
public import Lean.Util.FoldConsts
public import Lean.Elab.InfoTree.Types
public import Lean.Util.UsedByChecks
public import Lean.Util.ModuleUsage.Basic
import all Lean.Util.ModuleUsage.Basic  -- for `objDigest` and `objDigests`
public import Lean.Util.ModuleUsage.Compiled
public import Lean.Util.ModuleUsage.TreeRegistry
import Lean.ExtraModUses
import Lean.Compiler.ImplementedByAttr
import Lean.Compiler.ExternAttr
import Init.Data.String.Legacy  -- for `String.splitOn`
import Lean.Compiler.CSimpAttr
import Lean.Compiler.ModPkgExt
import Lean.Compiler.LCNF.Passes
import Lean.Compiler.LCNF.Simp.ConstantFold
import Lean.ReducibilityAttrs
import Lean.Meta.Instances
import Lean.Class
import Lean.Meta.UnificationHint
import all Lean.Compiler.MetaAttr  -- for `declMetaEntriesRaw`
import all Lean.Environment  -- for the raw readers of the usage writer's bookkeeping
import all Lean.ConstTrie  -- for `SealedData.get`, which reads the imported module data unrecorded
import Lean.Compiler.LCNF.Specialize
import Lean.Elab.InfoTree.Util
import Lean.Util.CollectAxioms
import Lean.Util.Profile
import Init.Data.String.TakeDrop
import Init.Data.String.Search
import Init.Data.String.Iterate
public import Lean.Setup
import Lean.Util.ModuleUsage.Prefilter
public section

/-!
Usage data for Lake's usage cutoff: meaning digests of a module's declarations (written into its `.olean`
when Lean runs with `--usage`), and the `.usage` sidecar recording, per imported module, the digests of
the declarations the module used, from which Lake decides whether the module must be compiled again.

A digest covers a declaration's kernel data, the axioms its module exports for it (`storedExportedAxioms?`, from which
importers compute their own) and its compiled interface (`compiledEnc`), Merkle-closed over the declarations these
refer to. Compiler-only names (`f._redArg`, `g._at_.h.spec_0`, ...) fold into an owner, a kernel constant of the same
module (`ownerOf`), whose digest covers them.

Code run during compilation also records imported kernel and extension reads. Extension digests
are separate from declaration and closure digests: an unread docstring or attribute does not
invalidate a module. Public state callbacks and deferred values remain recorded during output. The kernel records each
constant whose value it unfolds; `writeUsage` lists the imported ones in the `.bodyreads` sidecar, whose layout its
docstring gives.

Exact, non-Merkle digests (`ownTheorems`) of each theorem's kernel data, with proof binders and metadata, and of each
declaration's entries in the own tables but its compiled code (`compiledCodeTables`), which public readers return whole
while the own digest encodes only what the compiler reads, serve by-name and all-constant observations without changing
semantic own or moduleDigest. A by-name observation of a name `used` holds or a `used` node refers to keeps its exact
row alone: `used` covers the semantic digest, which leaves out what the observer sees.

Every digest the `.olean` carries is a function of the module's own outputs and of the imported data its compile read
(the digests of its `used` nodes): a build that keeps a module whose reads are unchanged then holds the `.olean` a
fresh compile writes. The closure digest (`closureDigest`), which covers the compiler tables of modules the compile
need not have read, is computed when the usage data is written and recorded in the `.usage` alone.
-/

namespace Lean.ModuleUsage

@[extern "lean_usage_register_digested"]
private def registerDigestedTables (names : @& Array Name) : BaseIO Unit := pure ()

/-- Installs only the existing own-digest inventory for precise extension lookups, and seals the toolchain's
registrations (`sealToolchainCode`) before the compile's imports run their initializers. -/
def prepareReadRecording : BaseIO Unit :=
  unless Internal.isStage0 () do
    registerDigestedTables (digestedOwnTables.toArray ++ #[`Lean.exportedAxiomsExt])
    sealToolchainCode

/-- Everything of `c`'s kernel data except its own name and the meaning of the constants it refers to; its mutual
block (`all`), which the import compares between two copies of a theorem (`subsumesInfo`), tags `c` instead of naming
it. Types and every value but a theorem's keep binder names and infos (`BinderMode.namesInfos`) and every `mdata`
payload (`MDataMode.eqv`): the compiler reads binders and `[borrowed]` annotations from imported values, from
`@[macro_inline]` bodies it inlines and from type aliases it unfolds into code types, and elaboration and inlining
copy them, `mdata` included, into the importer's own terms and `.olean`. A theorem's proof is never compiled or
copied, so its binders' names and infos and its `mdata` are left out; proof-mode annotations in proofs carry
fresh-name counters that differ between two builds of the same sources. -/
def localHash (c : ConstantInfo) : Digest :=
  let v := exprDigest .namesInfos .eqv
  let e := ({} : Enc).names c.levelParams |>.digest (v c.type)
  let all (e : Enc) (ns : List Name) := ns.foldl (init := e.nat ns.length) fun e n =>
    if n == c.name then e.u8 0 else e.u8 1 |>.name n
  let e := match c with
    | .defnInfo d => hintsEnc (all (e.u8 1) d.all |>.digest (v d.value)) d.hints |> (safetyEnc · d.safety)
    | .thmInfo t => all (e.u8 2) t.all |>.digest (exprDigest .none .none t.value)
    | .opaqueInfo o => all (e.u8 3) o.all |>.digest (v o.value) |>.bool o.isUnsafe
    | .axiomInfo a => e.u8 4 |>.bool a.isUnsafe
    | .quotInfo q => e.u8 5 |>.u8 (match q.kind with | .type => 0 | .ctor => 1 | .lift => 2 | .ind => 3)
    | .inductInfo i => e.u8 6 |>.names i.ctors |>.names i.all |>.nat i.numParams |>.nat i.numIndices
      |>.nat i.numNested |>.bool i.isRec |>.bool i.isUnsafe |>.bool i.isReflexive
    | .ctorInfo k => e.u8 7 |>.name k.induct |>.nat k.cidx |>.nat k.numParams |>.nat k.numFields
      |>.bool k.isUnsafe
    | .recInfo r => r.rules.foldl (init := e.u8 8 |>.names r.all |>.nat r.numParams |>.nat r.numIndices
        |>.nat r.numMotives |>.nat r.numMinors |>.bool r.k |>.bool r.isUnsafe |>.nat r.rules.length)
      fun e (rl : RecursorRule) => e.name rl.ctor |>.nat rl.nfields |>.digest (v rl.rhs)
  e.finish

/-- The parts of `c` a decision tells apart when its digest changed (LINUX-4034), as one digest: `hi` a hash of its
statement (universe parameters and type, `localHash`'s view of the type) and `lo` of its unfolding status (its kind,
its reducibility hints and safety, and its reducibility attribute in `env`). Local, not Merkle: the parts only name the
cause of a change that the digest decided. -/
def constParts (env : Environment) (c : ConstantInfo) : Digest :=
  let stmt := (({} : Enc).names c.levelParams |>.digest (exprDigest .namesInfos .eqv c.type)).finish
  let kind : Enc := match c with
    | .defnInfo d => hintsEnc (({} : Enc).u8 1) d.hints |> (safetyEnc · d.safety)
    | .thmInfo _ => ({} : Enc).u8 2
    | .opaqueInfo o => ({} : Enc).u8 3 |>.bool o.isUnsafe
    | _ => ({} : Enc).u8 0
  let red : UInt8 := match getReducibilityStatusCore env c.name with
    | .reducible => 0 | .semireducible => 1 | .irreducible => 2 | .implicitReducible => 3 | .instanceReducible => 4
  ⟨stmt.lo, (kind.u8 red).finish.lo⟩

/-- The constants `c`'s kernel meaning depends on: those in its type and value, its inductive's block and
constructors, its recursor rules' right-hand sides, and its `implemented_by` target. The constants of an axiom's,
definition's, theorem's or opaque's type and value come from one native walk of both (`exprConsts`), so that a subterm
they share is visited once. -/
def refs (env : Environment) (c : ConstantInfo) : Array Name :=
  let s : NameSet := match c with
    | .axiomInfo _ | .defnInfo _ | .thmInfo _ | .opaqueInfo _ =>
      (exprConsts ((c.value? (allowOpaque := true)).elim c.type (.app c.type ·))).foldl (·.insert ·) {}
    | _ => c.getUsedConstantsAsSet
  let s : NameSet := match c with
    | .inductInfo i => i.all.foldl (·.insert ·) s
    | .ctorInfo k => s.insert k.induct
    | .recInfo r => r.rules.foldl (fun s rl => rl.rhs.getUsedConstants.foldl (·.insert ·) (s.insert rl.ctor)) s
    | _ => s
  let s := match Compiler.getImplementedBy? env c.name with | some t => s.insert t | none => s
  s.toArray.qsort Name.quickLt

/-- For a specialization prefix `g._at_.o` (a specialization of `g` that `o` created), `o`: the components after
the first `_at_`, joined by `Name.appendCore` (`Name.append` would treat a `_hyg` component as macro scopes, which
`o` can contain in the middle). A specialization created inside another specialization is
`g._at_.g'._at_.o.spec_M`, whose creator `g'._at_.o.spec_M` is itself a specialization name that strips to `o`.
Folding does not depend on the result being the creator: writer and reader strip the same way, and an owner's
digest covers whatever folds into it. -/
def atOwner? (p : Name) : Option Name :=
  let cs := p.components
  match cs.findIdx? (· == `_at_) with
  | some j =>
    let o := (cs.drop (j + 1)).foldl Name.appendCore .anonymous
    if o.isAnonymous then none else some o
  | none => none

/-- `x` with one compiler suffix removed, or `none` at a single component. A specialization `g._at_.o.spec_N`
gives `o`, the declaration that created it; otherwise the last component goes, before the macro scopes if `x`
ends in them (`f._lam_0._@.M._hyg.3` gives `f._@.M._hyg.3`) and after them if not
(`f._@.M._hyg.3._boxed` gives `f._@.M._hyg.3`). -/
def stripSuffix? (x : Name) : Option Name :=
  if x.hasMacroScopes then
    let v := extractMacroScopes x
    (go v.name).map fun n => ({ v with name := n } : MacroScopesView).review
  else go x
where
  go : Name → Option Name
    | .str p s =>
      if s.startsWith "spec_" then (atOwner? p).orElse fun _ => if p.isAnonymous then none else some p
      else if p.isAnonymous then none else some p
    | .num p _ => if p.isAnonymous then none else some p
    | .anonymous => none

/-- The first of `x` and its successive `stripSuffix?` results that `isNode` accepts, or `x`. -/
def ownerOf (isNode : Name → Bool) (x : Name) : Name := Id.run do
  let mut c := x
  for _ in [0:x.getNumParts + 1] do
    if isNode c then return c
    match stripSuffix? c with
    | some p => c := p
    | none => return x
  return x

/-- The suffixes the compiler and the `Meta` functions it calls append to a declaration's name to look a constant up:
`X._sunfold` (`Meta.mkSmartUnfoldingNameFor`; `whnf` unfolds `X` through it, or not at all), `X._unsafe_rec`
(`Compiler.mkUnsafeRecName`; compiled in place of `X`, and its `noncomputable` mark read for every use of `X`) and
`T.casesOn` (`mkCasesOnName`; its `implemented_by` rewrites every `cases` on `T`). No term mentions the derived
constant, so a digest covers it three ways: it is a reference of its base when both are in one module
(`ownNodes`), a module that uses or defines the base uses it (`derivedReads`), and a module that defines it for
another module's base lists it in its `tableDigest`, so that its appearing rebuilds every module downstream. -/
def derivedSuffixes : List String := ["_sunfold", "_unsafe_rec", "casesOn"]

/-- The base of a derived constant name (`derivedSuffixes`). -/
def derivedBase? : Name → Option Name
  | .str p s => if derivedSuffixes.contains s then some p else none
  | _ => none

/-- How many prefixes `internalPrefixes n` lists: the components after `n`'s root-most internal one (one that starts
with `_`) and one more, or none if no component is internal. -/
private def internalPrefixCount (n : Name) : Nat :=
  go n 0 0
where
  /-- `t` components walked so far, `k` the count up to the root-most internal component met. -/
  go : Name → Nat → Nat → Nat
    | .str p s, t, k => go p (t + 1) (if s.front == '_' then t + 1 else k)
    | .num p _, t, k => go p (t + 1) k
    | .anonymous, _, k => k

/-- The prefixes of `n` whose attributes the compiler reads when it compiles a use of `n`: while the name is internal
(a component starts with `_`), its `getPrefix` (`hasNeverExtractAttribute`; `toDecl` reads the base of an
`_unsafe_rec` name, `isUnsafeRecName?`). A prefix stays internal down to the root-most internal component, so these
are the first `internalPrefixCount n` prefixes, longest first. -/
def internalPrefixes (n : Name) : Array Name := Id.run do
  let k := internalPrefixCount n
  let mut out := Array.emptyWithCapacity k
  let mut c := n
  for _ in [0:k] do
    c := c.getPrefix
    out := out.push c
  return out

/-- `ps` with `internalPrefixes x`. The walk stops at the first prefix `ps` holds, since the prefixes after it are that
prefix's own `internalPrefixes`: the result holds every name's `internalPrefixes` if each name `ps` held before the
first call is passed here too. -/
def addInternalPrefixes (ps : NameHashSet) (x : Name) : NameHashSet := Id.run do
  let mut ps : Std.HashSet Name := ps
  let mut c := x
  for _ in [0:internalPrefixCount x] do
    c := c.getPrefix
    let (had, ps') := ps.containsThenInsert c
    ps := ps'
    if had then break
  return ps

/-- The entry that opens a module's digest payload in its `.olean`, before the module's digests sorted by name
(`Markers.entries`). Its name is never looked up, so no user constant can collide with it. Like the digests, it is a
function of the module's own outputs; the closure digest, which covers other modules' tables, is in the `.usage` alone
(`writeUsage`). -/
structure Markers where
  /-- The digest of the names the module provides to importers' resolvers and of the imported declarations it gives
  a non-local attribute (`providesDigestOf`). -/
  provides : Digest
  deriving Inhabited

/-- `m`'s payload entries, in payload order. -/
def Markers.entries (m : Markers) : Array (Name × Digest) := #[(.anonymous, m.provides)]

/-- The number of marker entries: the index of a payload's first digest. -/
def Markers.count : Nat := (default : Markers).entries.size

/-- The markers of a module's payload, or `none` if it is empty (its `.olean` carries no digests). -/
def Markers.ofPayload? (payload : Array (Name × Digest)) : Option Markers := do
  let #[(_, provides)] := payload.extract 0 count | none
  return { provides }

structure State where
  /-- Per imported module, its digest payload at the level the current module loaded it: empty if its `.olean` carries
  no digests (written without `lean --usage`, or by a toolchain without this extension); otherwise its
  `Markers.entries`, then its digests sorted by name. For a `module` file loaded at the exported level these are its
  exported digests (E), for one loaded with its private part (`import all`, or a non-module importer) its private
  digests (P). -/
  importedModuleEntries : Array (Array (Name × Digest)) := #[]
  /-- The current module's private digests and markers, if `setLocalDigests` stored them for the `.olean` write. -/
  localDigests? : Option (Array (Name × Digest) × Markers) := none
  /-- A `module` file's exported digests and markers (E), if `setLocalDigests` stored them. -/
  localExported? : Option (Array (Name × Digest) × Markers) := none
instance : Inhabited State := ⟨{}⟩

/-- The digest of node `c` if module `i` (the module defining `c`) wrote one. -/
def State.findAt? (s : State) (i : ModuleIdx) (c : Name) : Option Digest := do
  let es ← s.importedModuleEntries[i.toNat]?
  (·.2) <$> es.binSearch (c, default) (fun a b => Name.quickLt a.1 b.1) (lo := Markers.count)

/-- The digest a compile depends on for the imported name `c`: the resolver's module's; when `c` has kernel declarers
besides that module (`Environment.getKernelDeclarersIfOther?`), a digest of that digest and each declarer's, in import
order. -/
def State.digestOf (s : State) (env : Environment) (c : Name) : Option Digest :=
  let r? := env.getModuleIdxFor? c
  let d? := r?.bind (s.findAt? · c)
  match env.getKernelDeclarersIfOther? c r? with
  | none => d?
  | some ks => some (({} : Enc).opt d? Enc.digest |>.array ks fun e k => e.opt (s.findAt? k c) Enc.digest).finish

/-- Whether module `i`'s `.olean` carries digests (it has the marker entries). -/
def State.hasEntries (s : State) (i : ModuleIdx) : Bool :=
  !(s.importedModuleEntries[i.toNat]?.getD #[]).isEmpty

/-- A module's `moduleDigest`: a digest of its digests (`own`, sorted by name), as its `.usage` records it. -/
def moduleDigestOf (own : Array (Name × Digest)) : Digest :=
  (({} : Enc).array own fun e (n, d) => e.name n |>.digest d).finish

/-- Module `i`'s `moduleDigest` as the current module imported it, from its `.olean`, or `none` if it carries no
digests. -/
def State.importedModuleDigest? (s : State) (i : ModuleIdx) : Option Digest := do
  let es ← s.importedModuleEntries[i.toNat]?
  _ ← Markers.ofPayload? es
  return moduleDigestOf (es.extract Markers.count es.size)

/-- Module `i`'s provides digest (`providesDigestOf`), from its `.olean`, or `none` if it carries no digests. -/
def State.importedProvides? (s : State) (i : ModuleIdx) : Option Digest := do
  (·.provides) <$> Markers.ofPayload? (← s.importedModuleEntries[i.toNat]?)

/-- The node of the imported name `x`, found in the digests of module `i?`, the resolver's answer for `x`: a module's
nodes are its kernel constants and the compiler-only names that fold into none (`ownNodes`), so the first of `x`'s
`ownerOf` candidates among them is the owner that module folded `x` into. `x` itself if `x` is local or its module
carries no digests. -/
def State.ownerOf (s : State) (i? : Option ModuleIdx) (x : Name) : Name :=
  match i? with
  | some i => if s.hasEntries i then ModuleUsage.ownerOf (fun c => (s.findAt? i c).isSome) x else x
  | none => x

/-- The imported nodes a use of the imported name `x` depends on: its node in the resolver's module (`ownerOf`), and
`x` itself when `x` has kernel declarers besides that module (`Environment.getKernelDeclarersIfOther?`), whose nodes
include each of their kernel constants. -/
def State.usedNodes (s : State) (env : Environment) (x : Name) : Array Name :=
  let r? := env.getModuleIdxFor? x
  let o := s.ownerOf r? x
  if o != x && (env.getKernelDeclarersIfOther? x r?).isSome then #[o, x] else #[o]

/-- The payload entries of `own` with its markers. -/
private def payloadOf (o : Option (Array (Name × Digest) × Markers)) : Array (Name × Digest) :=
  o.elim #[] fun (own, markers) => markers.entries ++ own

/-- Private, so that a module's code cannot rewrite the digests it sees for its imports. -/
private builtin_initialize ext : PersistentEnvExtension (Name × Digest) (Name × Digest) State ←
  registerPersistentEnvExtensionWithPolicy (usagePolicy := { stateImports := false, moduleEntries := false, pureImport := some true }) {
    mkInitial := pure {}
    addImportedFn := fun es => pure { importedModuleEntries := es }
    addEntryFn := fun s _ => s
    -- A `module` file's exported and server parts carry its exported digests (E), which describe its exported view
    -- alone, so that its `.olean` changes only when that view does; its private part carries the private digests (P),
    -- which cover private constants and unexposed bodies. An importer loads the payload of the level it reads. A
    -- non-module file is written and read at the private level.
    exportEntriesFnEx := fun _ s =>
      let e := payloadOf s.localExported?
      { exported := e, server := e, «private» := payloadOf s.localDigests? }
    asyncMode := .mainOnly
  }

/-- The exported digests (E) of the `module` files an importer loads with their private part, which `ext` gives it
their private digests of. -/
structure ExportedState where
  importedModuleEntries : Array (Array (Name × Digest)) := #[]
  /-- The current module's exported payload, as `State.localExported?`. -/
  local? : Option (Array (Name × Digest) × Markers) := none
instance : Inhabited ExportedState := ⟨{}⟩

/-- A `module` file's exported digests (E) again in its private part, for an importer that loads that part: its own
exported digests refer to an import's exported digests, and its reads in the exported view are checked against them. -/
private builtin_initialize extE : PersistentEnvExtension (Name × Digest) (Name × Digest) ExportedState ←
  registerPersistentEnvExtensionWithPolicy (usagePolicy := { stateImports := false, moduleEntries := false, pureImport := some true }) {
    mkInitial := pure {}
    addImportedFn := fun es => pure { importedModuleEntries := es }
    addEntryFn := fun s _ => s
    exportEntriesFnEx := fun _ s => { exported := #[], server := #[], «private» := payloadOf s.local? }
    asyncMode := .mainOnly
  }

/-- The digests of every imported module, from their `.olean` files (`ext`): private, as it reads them unrecorded,
for the usage writer. -/
private def state (env : Environment) : State := ext.getStateRaw (asyncMode := .mainOnly) env

/-- The kind bit of a name a module lists among its kernel constants (`ModuleData.constNames`). -/
def kernelKind : UInt8 := 1
/-- The kind bit of a name a module lists among its compiled names (`ModuleData.extraConstNames`). -/
def extraKind : UInt8 := 2

set_option compiler.ignoreBorrowAnnotation true in
@[extern "lean_get_ir_extra_const_names"]
private opaque irExtraConstNames (env : Environment) (level : OLeanLevel) (includeDecls := false) : Array Name

/-- The names the current module provides to its importers' resolvers (`Environment.getModuleIdxFor?`): its kernel
constants and its compiled names, each sorted, as its `.olean` lists them at the private level (`mkModuleData`), the
level at which a non-`module` file is written and read and at which a `module` file's private part is. -/
def ownProvides (env : Environment) : Array Name × Array Name :=
  let priv := env.setExporting false
  let kernel := priv.toKernelEnv.constants.foldStage2 (fun ns n _ => ns.push n) #[]
  (kernel.qsort Name.quickLt, (irExtraConstNames priv .private).qsort Name.quickLt)

/-- The current module's kernel constants as `mkModuleData` writes them at the exported level, each with its `refs`:
every kernel constant whose exported form `Environment.find?` gives under `setExporting true` (a theorem, and a
definition or opaque that is not exposed, as an axiom; a private declaration not at all), in that form, sorted by
name as the serializer sorts them. The refs are those of the exported form. -/
def exportedConsts (env : Environment) : Array (Name × ConstantInfo × Array Name) :=
  let pub := env.setExporting true
  let cs := env.toKernelEnv.constants.foldStage2 (fun cs n _ =>
    match pub.find? n with
    | some ci => cs.push (n, ci, refs pub ci)
    | none => cs) (#[] : Array (Name × ConstantInfo × Array Name))
  cs.qsort fun a b => Name.quickLt a.1 b.1

/-- The names a `module` file provides to the resolvers of importers that load its exported level: its exported kernel
constants (`exportedConsts`) and its compiled names at that level (`getIRExtraConstNames`), each sorted. -/
def exportedProvides (env : Environment) (consts : Array (Name × ConstantInfo × Array Name)) :
    Array Name × Array Name :=
  (consts.map (·.1), (irExtraConstNames env .exported).qsort Name.quickLt)

/-- The imported declarations the current module gives a non-local attribute (`indirectModUseExt`), sorted: an
importer that records an extra module use of one of them (`recordExtraModUseFromDecl`) records this module too. -/
def ownIndirect (env : Environment) : Array Name :=
  ((indirectModUseExt.getEntries env).toArray.map (·.declName)).qsort Name.quickLt |>.eraseReps

/-- A digest of a module's `ownProvides` and `ownIndirect`, which its `.olean` carries (`Markers.provides`) and its
`.usage` records. -/
def providesDigestOf (provides : Array Name × Array Name) (indirect : Array Name) : Digest :=
  (({} : Enc).array provides.1 Enc.name |>.array provides.2 Enc.name |>.array indirect Enc.name).finish

/-- The current module's `ownProvides`, and a `module` file's `exportedProvides`, once `setLocalDigests` stored them,
each exported as the two arrays: the exported provides at the exported and server levels, the private ones at the
private level, as `ext`. -/
private builtin_initialize providesExt :
    PersistentEnvExtension (Array Name) (Array Name)
      (Option ((Array Name × Array Name) × Option (Array Name × Array Name))) ←
  registerPersistentEnvExtensionWithPolicy (usagePolicy := { stateImports := false, moduleEntries := false, pureImport := some true }) {
    mkInitial := pure none
    addImportedFn := fun _ => pure none
    addEntryFn := fun s _ => s
    exportEntriesFnEx := fun _ s =>
      let arrays (p : Array Name × Array Name) := #[p.1, p.2]
      let e := (s.bind (·.2)).elim #[] arrays
      { exported := e, server := e, «private» := s.elim #[] (arrays ·.1) }
    asyncMode := .mainOnly
  }

/-- The kind bits (`kernelKind`, `extraKind`) with which `provides` (the arrays of `ownProvides`) lists `n`. -/
def kindsIn (kernel extra : Array Name) (n : Name) : UInt8 :=
  (if kernel.binSearchContains n Name.quickLt then kernelKind else 0) |||
    (if extra.binSearchContains n Name.quickLt then extraKind else 0)

/-- Imported module `i`'s `ownProvides`, from its `.olean`: empty arrays if it carries no digests. Private, as it reads
them unrecorded, for the usage writer. -/
private def importedOwnProvides (env : Environment) (i : ModuleIdx) : Array Name × Array Name :=
  let es := providesExt.getModuleEntriesRaw env i
  (es[0]?.getD #[], es[1]?.getD #[])

/-- The current module's own constants, from the kernel environment, each with its `refs`. -/
def ownConsts (env : Environment) : Array (Name × ConstantInfo × Array Name) :=
  env.checked.get.constants.foldStage2 (fun cs n ci => cs.push (n, ci, refs env ci)) #[]

/-- A unit of the current module's digests: a kernel constant, or a compiler-only name with no kernel constant
to fold into, with every compiler-only name folded into it. -/
structure Node where
  name : Name
  /-- The node's kernel data and exported axioms, and the compiled interfaces of its name and its folded names
  (sorted, each named), with the module's package, which every native symbol of the module carries. -/
  localDigest : Digest
  /-- The nodes the node refers to (kernel references and compiled mentions, each mapped to its node), sorted,
  without the node itself. -/
  refs : Array Name
  deriving Inhabited

/-- The current module's nodes, from its kernel constants (`consts`) and the axioms `storeExportedAxioms` stored for
them. Private: the nodes' references map caller-given names to the owners in their modules' digests. -/
private def ownNodes (env : Environment) (consts : Array (Name × ConstantInfo × Array Name)) : Array Node := Id.run do
  let s := state env
  let lc := LocalCompiled.ofEnv env
  let axioms := (storedExportedAxioms? env).getD #[]
  let kernel : Std.HashMap Name (ConstantInfo × Array Name) :=
    consts.foldl (fun m (n, ci, rs) => m.insert n (ci, rs)) {}
  let mut folded : Std.HashMap Name (Array Name) := {}
  for x in (compiledNames env lc).toArray do
    unless kernel.contains x do
      folded := folded.alter (ownerOf kernel.contains x) fun o => some ((o.getD #[]).push x)
  let localOwner (x : Name) : Name :=
    if kernel.contains x || folded.contains x then x else ownerOf kernel.contains x
  -- Each base of the module with its derived constants of the module (`derivedBase?`).
  let fwd : Std.HashMap Name (Array Name) := consts.foldl (init := {}) fun m (n, _) =>
    match derivedBase? n with
    | some p => if kernel.contains p then m.alter p fun o => some ((o.getD #[]).push n) else m
    | none => m
  let pkg := env.getModulePackage?
  let names := consts.map (·.1) ++ (folded.toArray.filterMap fun (n, _) => if kernel.contains n then none else some n)
  return names.map fun n => Id.run do
    let k? := kernel[n]?
    let axs? := (axioms.binSearch (n, #[]) (Name.quickLt ·.1 ·.1)).map (·.2)
    let e := ({} : Enc).opt pkg Enc.str |>.opt k? (fun e (ci, _) => e.digest (localHash ci))
      |>.opt axs? (·.array · Enc.name)
    let mut c : CEnc := { e }
    c := compiledEnc env lc n c
    let fs := (folded.getD n #[]).filter (· != n) |>.qsort Name.quickLt
    c := c.nat fs.size
    for x in fs do
      c := compiledEnc env lc x (c.name x)
    -- A base of the module refers to its derived constants of the module, which no term mentions.
    let mentions := (k?.elim #[] (·.2)).foldl (·.insert ·) ((fwd.getD n #[]).foldl (·.insert ·) c.ms)
    let rs : NameSet := mentions.foldl (init := {}) fun rs m =>
      let os := if (env.getModuleIdxFor? m).isSome then s.usedNodes env m else #[localOwner m]
      os.foldl (fun rs o => if o == n then rs else rs.insert o) rs
    { name := n, localDigest := c.e.finish, refs := rs.toArray.qsort Name.quickLt }

/-- Digests of the current module's nodes: SCCs in dependency order; each SCC's digest hashes its members'
names and local digests with the name and digest of every node outside it that they refer to, a node of another
module with its digest from `digestOf` (tagged absent if it has none). -/
private def computeWith (nodes : Array Node) (digestOf : Name → Option Digest) : Array (Name × Digest) := Id.run do
  let byName : Std.HashMap Name Node := nodes.foldl (fun m n => m.insert n.name n) {}
  let sccs := SCC.scc (nodes.map (·.name)).toList fun n => byName[n]!.refs.toList.filter byName.contains
  let mut out : Std.HashMap Name Digest := {}
  for scc in sccs do
    let members := NameSet.ofList scc
    let d := ({} : Enc).array (scc.toArray.qsort Name.quickLt) (fun e m =>
      let node := byName[m]!
      e.name m |>.digest node.localDigest |>.array (node.refs.filter (!members.contains ·)) fun e r =>
        e.name r |>.opt (out[r]? <|> digestOf r) Enc.digest) |>.finish
    for m in scc do out := out.insert m d
  return (nodes.map fun n => (n.name, out[n.name]!)).qsort fun a b => Name.quickLt a.1 b.1

/-- `localDigests` of `nodes`, which the usage writer computed (`ownNodes`): private, as other nodes would read the
digests of the imported declarations they name unrecorded. Each import's digests are those of the level the current
module loaded it at (`State`). -/
private def localDigestsOf (env : Environment) (nodes : Array Node) : Array (Name × Digest) :=
  computeWith nodes ((state env).digestOf env)

/-- The digests of the current module's nodes (`ownNodes`). -/
@[noinline]
def localDigests (env : Environment) : Array (Name × Digest) :=
  localDigestsOf env (ownNodes env (ownConsts env))

/-- The imported constants the compiler reads by a name derived from one of `xs` when it compiles a use of it: each
one's derived constants (`derivedSuffixes`) and the prefixes whose attributes it reads with its own
(`internalPrefixes`). Each name is looked up once. -/
def derivedReads (env : Environment) (xs : NameHashSet) : Array Name :=
  let (derived, prefixes) := (xs : Std.HashSet Name).fold (init := (#[], ({} : NameHashSet))) fun (ds, ps) x =>
    (derivedSuffixes.foldl (fun ds s => ds.push (x.str s)) ds, addInternalPrefixes ps x)
  (derived ++ (prefixes : Std.HashSet Name).toArray).filter fun d => (env.getModuleIdxFor? d).isSome && env.contains d

/-- Per module, sorted: each imported node the current module depends on, with its digest in that module. The nodes
are the `State.usedNodes` of every imported name that the current module's nodes refer to or that is in `extra`, and
of every imported constant the compiler reads by a name derived from one of those or from a node (`derivedReads`),
and every imported kernel constant several modules declare (`Environment.getImportedKernelDuplicatesRaw`): the import
keeps a copy chosen from all of theirs, which an import's node may reach. Each is listed under the resolver's module
and, when `Environment.getKernelDeclarersIfOther?` lists declarers, under each of them. A node without a digest in a
module (its `.olean` carries none) is left out there. -/
private def moduleUsed (env : Environment) (extra : NameSet) (nodes := ownNodes env (ownConsts env)) :
    Array (Name × Array (Name × Digest)) :=
  let s := state env
  -- Hash sets: only membership matters until the end, where each module's names (unique, since `used` is a set and a
  -- name goes under each module once) are sorted.
  let used : NameHashSet := extra.foldl (init := {}) fun u x => (s.usedNodes env x).foldl (·.insert ·) u
  let used := nodes.foldl (init := used) fun u n => n.refs.foldl (·.insert ·) u
  let sources := nodes.foldl (·.insert ·.name) (extra.foldl (·.insert ·) used)
  let used := (derivedReads env sources).foldl (fun u d => (s.usedNodes env d).foldl (·.insert ·) u) used
  let used := env.getImportedKernelDuplicatesRaw.foldl (·.insert ·.1) used
  -- Grouped by module index; distinct indices are distinct modules.
  let push (m : Array (Array (Name × Digest))) (i : ModuleIdx) (c : Name) :=
    match s.findAt? i c with
    | some d => m.modify i.toNat (·.push (c, d))
    | none => m
  let byMod := (used : Std.HashSet Name).fold (init := Array.replicate env.header.modules.size #[]) fun m c =>
    let r? := env.getModuleIdxFor? c
    let m := r?.elim m (push m · c)
    (env.getKernelDeclarersIfOther? c r?).elim m (·.foldl (fun m k => if r? == some k then m else push m k c) m)
  byMod.zipIdx.filterMap (fun (v, i) =>
      if v.isEmpty then none else some (env.header.modules[i]!.module, v.qsort fun a b => Name.quickLt a.1 b.1))
    |>.qsort fun a b => Name.quickLt a.1 b.1

private opaque ConstWalkerPointed : NonemptyType

/-- The state of the walks of `usedFromInfoTrees` and `reachedByRefs`, in `src/library/usage_digest.cpp`: the subterms
visited and their number, the metavariable context of the last walk, and the constants met. -/
private def ConstWalker : Type := ConstWalkerPointed.type

private instance : Nonempty ConstWalker := by exact ConstWalkerPointed.property

@[extern "lean_usage_const_walker_new"]
private opaque ConstWalker.new : BaseIO ConstWalker

/-- Adds the constants of `e` (those of its `const` and `proj` nodes) with its metavariables instantiated by `mctx`,
following assignments, and the pending metavariables of delayed ones, in place of building the instantiated term.
A visited subterm is not visited again: one without metavariables in the whole walk, one with metavariables until
a walk under another `mctx` (by pointer) begins. -/
@[extern "lean_usage_const_walker_walk"]
private opaque ConstWalker.walk (w : @& ConstWalker) (mctx : @& MetavarContext) (e : @& Expr) : BaseIO Unit

/-- `walk` for a term without metavariables, on a walker that `walk` never ran on, while the walks of `w` have visited
fewer than `limit` subterms in all: `false` if it stopped on reaching `limit` with subterms of `e` left to look at,
else `true`. The constants of the subterms it visited are met. -/
@[extern "lean_usage_const_walker_walk_within"]
private opaque ConstWalker.walkWithin (w : @& ConstWalker) (e : @& Expr) (limit : @& Nat) : BaseIO Bool

/-- The constants the walks met after the first `start` of them, in the order they were met. -/
@[extern "lean_usage_const_walker_names_from"]
private opaque ConstWalker.namesFrom (w : @& ConstWalker) (start : @& Nat) : BaseIO (Array Name)

/-- `init` plus every constant in a `TermInfo.expr` of `trees`, metavariables instantiated with the node's
`ContextInfo.mctx`, and every `FieldInfo.projName`. Visited subterms are shared by all nodes, so a subterm that
many nested nodes carry is walked once. Assignments are followed rather than instantiated, so the result can
keep a constant that instantiation's beta reduction would drop: a superset, never less. `trees` is borrowed: the
walker keeps unreferenced pointers into the trees' terms and contexts until `ConstWalker.namesFrom`. -/
def usedFromInfoTrees (trees : @& Array Elab.InfoTree) (init : NameSet) : BaseIO NameSet := do
  let w ← ConstWalker.new
  let used ← trees.foldlM (init := init) fun used t => t.foldInfoM (init := used) fun ctx i used => match i with
    | .ofTermInfo ti => do w.walk ctx.mctx ti.expr; return used
    | .ofFieldInfo fi => return used.insert fi.projName
    | _ => return used
  return (← w.namesFrom 0).foldl (·.insert ·) used

/-! Cross-module compiler tables: entries a module adds for declarations of other modules, which change how
every importer compiles without changing any digest of those declarations. -/

/-- Whether `n` is in `kernel`, a module's kernel constants as `ownProvides` lists them (sorted, realized constants
included): a fact of that module alone, whichever module an importer's resolver picks for `n`. -/
private def definedIn (kernel : Array Name) (n : Name) : Bool :=
  kernel.binSearchContains n Name.quickLt

/-- The derived constants (`derivedBase?`) among a module's kernel constants `kernel` whose base it does not define:
the compiler finds them by name when it compiles a use of the base in any module that also imports this one, and no
term mentions them. -/
private def foreignDerivedConsts (kernel : Array Name) : Array Name :=
  kernel.filter fun n => (derivedBase? n).any (!definedIn kernel ·)

/-- A discrimination-tree key, encoded so that two keys encode alike exactly when they are `==`, as the tree
compares them when it matches. -/
def discrKeyEnc (e : Enc) : Meta.DiscrTree.Key → Enc
  | .star => e.u8 0
  | .other => e.u8 1
  | .lit (.natVal n) => e.u8 2 |>.nat n
  | .lit (.strVal s) => e.u8 3 |>.str s
  | .fvar f n => e.u8 4 |>.name f.name |>.nat n
  | .const c n => e.u8 5 |>.name c |>.nat n
  | .arrow => e.u8 6
  | .proj s i n => e.u8 7 |>.name s |>.nat i |>.nat n

/-- What `tableDigest` reads of one module's cross-module compiler tables. -/
private structure TableEntries where
  csimp : Array (ScopedEnvExtension.Entry Compiler.CSimp.Entry)
  insts : Array (ScopedEnvExtension.Entry Meta.InstanceEntry)
  reds : Array (ScopedEnvExtension.Entry (Name × ReducibilityStatus))
  classes : Array ClassEntry
  passes : Array Name
  folders : Array Compiler.LCNF.Simp.ConstantFold.FolderOleanEntry
  hints : Array (ScopedEnvExtension.Entry Meta.UnificationHintEntry)
  matchers : Array Meta.Match.Extension.Entry
  metas : Array Name

/-- Imported module `i`'s `TableEntries`, from its `.olean`. -/
private def TableEntries.ofModule (env : Environment) (i : ModuleIdx) : TableEntries where
  csimp := Compiler.CSimp.ext.ext.getModuleEntriesRaw env i
  insts := Meta.instanceExtension.ext.getModuleEntriesRaw env i
  reds := reducibilityExtraExt.ext.getModuleEntriesRaw env i
  classes := classExtension.getModuleEntriesRaw env i
  passes := Compiler.LCNF.passManagerExt.getModuleEntriesRaw env i
  folders := Compiler.LCNF.Simp.ConstantFold.folderExt.getModuleEntriesRaw env i
  hints := Meta.unificationHintExtension.ext.getModuleEntriesRaw env i
  matchers := Meta.Match.Extension.extension.getModuleEntriesRaw env i
  metas := declMetaEntriesRaw env i

/-- The current module's `TableEntries` as its importers read them (`ofModule env i`): the entries its `.olean`
exports at `level`, the level of the digests they go with (`ext`). -/
private def TableEntries.ofExports (env : Environment) (level : OLeanLevel := .private) : TableEntries where
  csimp := (Compiler.CSimp.ext.ext.exportedEntriesRaw env).get level
  insts := (Meta.instanceExtension.ext.exportedEntriesRaw env).get level
  reds := (reducibilityExtraExt.ext.exportedEntriesRaw env).get level
  classes := (PersistentEnvExtension.exportedEntriesRaw classExtension env).get level
  passes := (Compiler.LCNF.passManagerExt.exportedEntriesRaw env).get level
  folders := (Compiler.LCNF.Simp.ConstantFold.folderExt.exportedEntriesRaw env).get level
  hints := (Meta.unificationHintExtension.ext.exportedEntriesRaw env).get level
  matchers := (PersistentEnvExtension.exportedEntriesRaw Meta.Match.Extension.extension env).get level
  metas := declMetaExportedEntries env level

/-- A digest of one module's entries in the cross-module compiler tables (`t`): `@[csimp]` replacements, instances
and classes declared for another module's declaration, reducibility set for another module's declaration,
unification hints, `@[cpass]` installers and constant folders, each hint (with its discrimination-tree keys),
installer and folder with its declaration's digest, matcher info and IR meta marks written for another module's
declaration, and its derived constants for another module's base with their digests (`foreignDerivedConsts`).
`kernel` is the module's kernel constants (`ownProvides`) and `ownDigest` its digests: which declarations are the
module's own comes from `kernel` alone, and an own declaration's digest from `ownDigest`. `digestOf` gives another
module's declaration's digest, through the resolver of the module that computes the digest.

Generic in the monad so that `TableRecord.ofExports` can record each name it asks `digestOf` about with the answer:
the result depends on nothing but `t`, `kernel`, `ownDigest` and those answers.

One digest per part, in the order of `tableParts` (LINUX-4034): each table of `digestedCrossTables`, and the derived
constants, which are in no table; `tablesDigest` combines them into the module's one digest. -/
@[specialize] private def tableDigestM {m : Type → Type} [Monad m] (t : TableEntries) (kernel : Array Name)
    (ownDigest : Name → Option Digest) (digestOf : Name → m (Option Digest)) : m (Array Digest) := do
  let foreign (n : Name) : Bool := !definedIn kernel n
  let insts := t.insts.filter fun e => match e with
    | .global a | .scoped _ a => a.globalName?.any foreign
  let classes := t.classes.filter (foreign ·.name)
  let matchers := t.matchers.filter (foreign ·.name)
  let metas := t.metas.filter foreign
  let digest (n : Name) : m (Option Digest) := if definedIn kernel n then pure (ownDigest n) else digestOf n
  let passes ← t.passes.mapM fun n => do return (n, ← digest n)
  let folders ← t.folders.mapM fun f => do return (f.declName, f.folderDeclName, ← digest f.folderDeclName)
  let hints ← t.hints.mapM fun e => do
    match e with
    | .global h | .scoped _ h => return (e, ← digest h.val)
  let derived := (foreignDerivedConsts kernel).map fun n => (n, ownDigest n)
  let digestEnc (e : Enc) (nd : Name × Option Digest) := e.name nd.1 |>.opt nd.2 Enc.digest
  return #[
    (({} : Enc).array t.csimp (scopedEnc fun e (c : Compiler.CSimp.Entry) =>
      let ⟨fromDeclName, toDeclName, thmName⟩ := c
      e.name fromDeclName |>.name toDeclName |>.name thmName)).finish,
    (({} : Enc).array insts (scopedEnc instanceEntryEnc)).finish,
    (({} : Enc).array t.reds (scopedEnc fun e ((n, st) : Name × ReducibilityStatus) =>
      reducibilityEnc (e.name n) st)).finish,
    (({} : Enc).array classes (fun e c =>
      let ⟨name, outParams, outLevelParams⟩ := c
      e.name name |>.nats outParams |>.nats outLevelParams)).finish,
    (({} : Enc).array passes digestEnc).finish,
    (({} : Enc).array folders (fun e (declName, n, d) => digestEnc (e.name declName) (n, d))).finish,
    (({} : Enc).array hints (fun e (x, d) => scopedEnc (fun e (h : Meta.UnificationHintEntry) =>
      digestEnc (e.array h.keys discrKeyEnc) (h.val, d)) e x)).finish,
    (({} : Enc).array matchers (fun e mt =>
      let ⟨name, info⟩ := mt
      (matcherInfoEnc { e := e.name name } info).e)).finish,
    (({} : Enc).array metas Enc.name).finish,
    (({} : Enc).array derived digestEnc).finish]

/-- The parts `tableDigestM` digests, in its order (LINUX-4034): the tables of `digestedCrossTables`, then the derived
constants of another module's base (`foreignDerivedConsts`), which are in no table. -/
def tableParts : Array Name := #[
  `Lean.Compiler.CSimp.ext, `Lean.Meta.instanceExtension, `reducibilityExtra, `Lean.classExtension,
  `Lean.Compiler.LCNF.passManagerExt, `Lean.Compiler.LCNF.Simp.ConstantFold.folderExt,
  `Lean.Meta.unificationHintExtension, `Lean.Meta.Match.Extension.extension,
  mkPrivateNameCore `Lean.Compiler.MetaAttr `Lean.declMetaExt, `derivedConsts]

/-- One module's table digest, from its parts (`tableDigestM`). -/
def tablesDigest (parts : Array Digest) : Digest :=
  (({} : Enc).array parts Enc.digest).finish

/-- The `tableDigestM` of imported module `i`'s entries (`TableEntries.ofModule`). Private, as it reads them
unrecorded, for the usage writer. -/
private def tableDigest (env : Environment) (i : ModuleIdx) (kernel : Array Name)
    (ownDigest digestOf : Name → Option Digest) : Array Digest :=
  Id.run <| tableDigestM (TableEntries.ofModule env i) kernel ownDigest (pure <| digestOf ·)

/-- The registered names of the environment extensions whose entries for other modules' names `tableDigest`
reads. The census test checks that every extension it classifies as a cross-module table is listed here. -/
def digestedCrossTables : List Name := [
  `Lean.Compiler.CSimp.ext, `Lean.Meta.instanceExtension, `reducibilityExtra, `Lean.classExtension,
  `Lean.Compiler.LCNF.passManagerExt, `Lean.Compiler.LCNF.Simp.ConstantFold.folderExt,
  `Lean.Meta.unificationHintExtension, `Lean.Meta.Match.Extension.extension,
  mkPrivateNameCore `Lean.Compiler.MetaAttr `Lean.declMetaExt]

/-- Imported module `i`'s kernel constants as its `ownProvides` lists them (sorted), from its `.olean`: empty if it
carries no digests. -/
private def importedKernel (env : Environment) (i : ModuleIdx) : Array Name :=
  (providesExt.getModuleEntriesRaw env i)[0]?.getD #[]

/-- The digest `closureDigest` takes of a declaration a cross-module table entry names: the current module's
(`ownMap`), else the one the compile depends on (`State.digestOf`). -/
def State.closureDigestOf (s : State) (env : Environment) (ownMap : Std.HashMap Name Digest) (n : Name) :
    Option Digest :=
  ownMap[n]? <|> s.digestOf env n

/-- A module's `tableDigest` as its importers compute it, stored in its `.olean` (`tableExt`) with the questions the
digest asked about other modules' declarations: an importer whose own answers to all of them are these takes
`parts` instead of computing them (`importedTableDigest`). -/
structure TableRecord where
  /-- `tableDigestM` of the module's exported entries (`TableEntries.ofExports`), kernel constants and digests, and
  these answers: one digest per part (`tableParts`). -/
  parts : Array Digest
  /-- Each name `tableDigestM` asked `digestOf` about, in order, with the answer. -/
  digests : Array (Name × Option Digest)
  deriving Inhabited

/-- The module's one table digest (`tablesDigest`). -/
def TableRecord.digest (r : TableRecord) : Digest := tablesDigest r.parts

/-- The current module's `TableRecord` at `level`: from its entries exported at that level
(`TableEntries.ofExports`), its kernel constants `kernel` and digests `own` at that level, answering `digestOf` (for
the private level, as the module's own `closureDigest` does, `State.closureDigestOf`). Private: it reads import data
without a record, and only the usage writer calls it. -/
private def TableRecord.ofExports (env : Environment) (own : Array (Name × Digest)) (kernel : Array Name)
    (digestOf : Name → Option Digest) (level : OLeanLevel := .private) : TableRecord :=
  let ownMap : Std.HashMap Name Digest := own.foldl (fun m (n, d) => m.insert n d) {}
  let answer (n : Name) : StateM (Array (Name × Option Digest)) (Option Digest) := do
    let d := ownMap[n]? <|> digestOf n
    modify (·.push (n, d))
    return d
  let (parts, digests) := (tableDigestM (TableEntries.ofExports env level) kernel (ownMap[·]?) answer).run #[]
  { parts, digests }

/-- Private like `ext`, which holds the module's other digests: the private record at the private level, a `module`
file's exported record at the exported and server levels. -/
private builtin_initialize tableExt :
    PersistentEnvExtension TableRecord TableRecord (Option (TableRecord × Option TableRecord)) ←
  registerPersistentEnvExtensionWithPolicy (usagePolicy := { stateImports := false, moduleEntries := false, pureImport := some true }) {
    mkInitial := pure none
    addImportedFn := fun _ => pure none
    addEntryFn := fun s _ => s
    exportEntriesFnEx := fun _ s =>
      let e := (s.bind (·.2)).toArray
      { exported := e, server := e, «private» := (s.map (·.1)).toArray }
    asyncMode := .mainOnly
  }

/-- Module `i`'s `TableRecord` at the level the current module loaded it, if its `.olean` has one. Private, as it reads
it unrecorded, for the usage writer. -/
private def tableRecord? (env : Environment) (i : ModuleIdx) : Option TableRecord :=
  (tableExt.getModuleEntriesRaw env i)[0]?

/-- Only the closure-valued metadata is persisted. The local declaration digests stay available for the sidecar without
duplicating them in the olean. The private read digests at the private level, a `module` file's exported ones at the
exported and server levels. -/
private builtin_initialize extDigestsExt :
    PersistentEnvExtension ImportReadDigests ImportReadDigests (Option (OwnReadDigests × Option OwnReadDigests)) ←
  registerPersistentEnvExtensionWithPolicy (usagePolicy := { stateImports := false, moduleEntries := false, pureImport := some true }) {
    mkInitial := pure none
    addImportedFn := fun _ => pure none
    addEntryFn := fun s _ => s
    exportEntriesFnEx := fun _ s =>
      let e := ((s.bind (·.2)).map (·.toImportReadDigests)).toArray
      { exported := e, server := e, «private» := ((s.map (·.1)).map (·.toImportReadDigests)).toArray }
  }

/-- A `module` file's exported read digests again in its private part, for an importer that loads that part and makes
reads in its exported view (as `extE`), with the rows of its declaration-keyed entries (`OwnReadDigests.extDecls`),
which that importer cannot digest from the private entries it loads. -/
private builtin_initialize extDigestsExtE :
    PersistentEnvExtension OwnReadDigests OwnReadDigests (Option OwnReadDigests) ←
  registerPersistentEnvExtensionWithPolicy (usagePolicy := { stateImports := false, moduleEntries := false, pureImport := some true }) {
    mkInitial := pure none
    addImportedFn := fun _ => pure none
    addEntryFn := fun s _ => s
    exportEntriesFnEx := fun _ s => { exported := #[], server := #[], «private» := s.toArray }
  }

private def entryDigest {α : Type} (value : α) : Digest :=
  (objDigest value).getD unvouchedDigest

/-- The entries of `entries` whose `key` is `some`, grouped by key with each group in its order in `entries`, and
each key's index in the groups. -/
@[specialize] private def keyedGroups {β : Type} (entries : Array β) (key : β → Option Name) :
    NameMap Nat × Array (Array β) := Id.run do
  let mut indices : NameMap Nat := {}
  let mut groups : Array (Array β) := #[]
  for e in entries do
    let some n := key e | continue
    if let some i := indices.find? n then
      groups := groups.modify i (·.push e)
    else
      indices := indices.insert n groups.size
      groups := groups.push #[e]
  return (indices, groups)

/-- Match private-level module output without allocating a second array of kernel names. -/
private def ownHeaderDigest (env : Environment) : Digest :=
  let e := ({} : Enc).bool env.header.isModule |>.array env.header.imports fun e imp =>
    e.name imp.module |>.bool imp.importAll |>.bool imp.isExported |>.bool imp.isMeta
  let e := env.checked.get.constants.foldStage2
    (fun (e : Enc) _ ci => e.u8 1 |>.name ci.name) e
  (e.u8 0 |>.array (irExtraConstNames env .private) fun e n => e.name n).finish

/-- `value`, of a boxed type, as an element of the array `objDigests` takes. -/
private def nonScalar {α : Type} (value : α) : NonScalar := unsafe unsafeCast value

/-- The value whose digest is a keyed row's: `some entry` for a key with one entry, else the key's entries in
order. The writer and the importer both digest it. -/
private def keyedEntriesValue (entries : Array EnvExtensionEntry) : NonScalar :=
  match entries with
  | #[entry] => nonScalar (some entry)
  | _ => nonScalar entries

/-- Each namespace's scoped entries of `entries`, as one array. The scoped registration helper guarantees this entry
shape; no object-layout guessing. -/
private unsafe def scopeGroupsUnsafe (entries : Array EnvExtensionEntry) : Array (Name × NonScalar) :=
  let entries : Array (ScopedEnvExtension.Entry EnvExtensionEntry) := unsafeCast entries
  let (indices, groups) := keyedGroups entries fun | .scoped ns _ => some ns | _ => none
  indices.foldl (init := #[]) fun rows ns i => rows.push (ns, unsafeCast groups[i]!)

@[implemented_by scopeGroupsUnsafe]
private opaque scopeGroups (entries : Array EnvExtensionEntry) : Array (Name × NonScalar)

/-- An extension the usage writer reads, with its entries as `writeModule` exports them at every level, computed once:
an exporter can run user code. -/
private structure ExtExport where
  ext : PersistentEnvExtension EnvExtensionEntry EnvExtensionEntry EnvExtensionState
  entries : OLeanEntries (Array EnvExtensionEntry)
  /-- The extension's registration as an indexed extension (`indexedExtensions`), if it has exactly one (Key 2). -/
  indexed? : Option IndexedExtension := none

/-- The extensions whose usage policy records module entries and the own tables that hold no compiled code, each with
its exported entries (`ExtExport`); for a `module` file, whose exported digests cover its exported compiled entries,
every own table (`digestedOwnTables`). -/
private def collectExports (env : Environment) : IO (Array ExtExport) := do
  let indexed ← indexedExtensions
  let mut out := #[]
  for ext in (← persistentEnvExtensionsRef.get) do
    let own := digestedOwnTables.contains ext.name &&
      (env.header.isModule || !compiledCodeTables.contains ext.name)
    unless ext.usagePolicy.moduleEntries || own do continue
    out := out.push { ext, entries := ext.exportedEntriesForOutput env, indexed? := (indexed[ext.name]?).join }
  return out

/-- The read digests of the current module's exports at `level`, exactly as importers that load that level read them
(`exports`); `nodes` are its digest nodes at that level (`ownNodes`, `exportedNodes`), `consts` its kernel constants
at that level (a theorem gives an exact row) and `header` its ordered header at that level. Hashing forces
thunks/tasks before writeModule, while their user code can still record imported reads. All values, those of every
extension, the theorems and the instance groups, share one memo. -/
private def ownReadDigestsAt (env : Environment) (exports : Array ExtExport) (level : OLeanLevel)
    (nodes : NameHashSet) (consts : Array (Name × ConstantInfo)) (header : Digest) : OwnReadDigests := Id.run do
  let mut values : Array NonScalar := #[]
  -- Each row holds the index in `values` of the value whose digest it takes.
  let mut modRows : Array (Name × Nat) := #[]
  let mut declRows : Array (Name × Name × Nat) := #[]
  let mut scopeRows : Array (Name × Name × Nat) := #[]
  -- Each own node's entries in the own tables (`digestedOwnTables`) but those of its compiled code
  -- (`compiledCodeTables`), exactly as importers load them, those of the compiler-only names it covers included
  -- (`ownerOf`): a public reader of such a table returns the whole entry, while the own digest that covers the read
  -- (`compiledEnc`) encodes only what the compiler reads of it.
  let mut ownEntries : NameMap (Array (Name × Name × NonScalar)) := {}
  -- Per indexed extension, each exported global entry's keys with the index of the entry's digest.
  let mut treeRows : Array (Name × TreeKind × Array (TreeEntryKeys × Nat)) := #[]
  for x in exports do
    let ext := x.ext
    let policy := ext.usagePolicy
    let ownKey? := if digestedOwnTables.contains ext.name && !compiledCodeTables.contains ext.name then
        (ext.entryKey?.map fun k e => some (k e)) <|> ownTableKey? ext.name
      else none
    unless policy.moduleEntries || ownKey?.isSome do continue
    let entries := x.entries.get level
    if let some key := ownKey? then
      let (indices, groups) := keyedGroups entries key
      for (n, i) in indices do
        ownEntries := ownEntries.alter (ownerOf nodes.contains n) fun es? =>
          some ((es?.getD #[]).push (ext.name, n, keyedEntriesValue groups[i]!))
    unless policy.moduleEntries do continue
    unless entries.isEmpty do
      modRows := modRows.push (ext.name, values.size)
      values := values.push (nonScalar entries)
      if policy.declKeyed && !digestedOwnTables.contains ext.name then
        if let some key := ext.entryKey? then
          let (indices, groups) := keyedGroups entries fun e => some (key e)
          for (n, i) in indices do
            declRows := declRows.push (ext.name, n, values.size)
            values := values.push (keyedEntriesValue groups[i]!)
      if policy.namespaceKeyed then
        if let some key := ext.entryKey? then
          let (indices, groups) := keyedGroups entries fun e => some (key e)
          for (ns, i) in indices do
            scopeRows := scopeRows.push (ext.name, ns, values.size)
            values := values.push (keyedEntriesValue groups[i]!)
      if policy.scoped then
        for (ns, es) in scopeGroups entries do
          scopeRows := scopeRows.push (ext.name, ns, values.size)
          values := values.push es
      if let some ix := x.indexed? then
        let mut rows : Array (TreeEntryKeys × Nat) := #[]
        for e in entries do
          if let some k := ix.keys e then
            rows := rows.push (k, values.size)
            values := values.push (nonScalar e)
        treeRows := treeRows.push (ext.name, ix.kind, rows)
  let mut theoremRows : Array (Name × Nat) := #[]
  for (n, ci) in consts do
    if let .thmInfo _ := ci then
      theoremRows := theoremRows.push (n, values.size)
      values := values.push (nonScalar ci)
  -- A declaration's exact row: its kernel data if it is a theorem, with its own-table entries if it has any.
  let mut exactRows : Array (Name × Nat) := #[]
  for (n, i) in theoremRows do
    match ownEntries.find? n with
    | none => exactRows := exactRows.push (n, i)
    | some es =>
      exactRows := exactRows.push (n, values.size)
      values := values.push (nonScalar (values[i]!, es))
      ownEntries := ownEntries.erase n
  for (n, es) in ownEntries.toArray do
    exactRows := exactRows.push (n, values.size)
    values := values.push (nonScalar es)
  let entries := (Meta.instanceExtension.ext.exportedEntriesRaw env).get level
  let (instances, groups) := keyedGroups entries fun
    | .global a | .scoped _ a =>
      if let some (Meta.DiscrTree.Key.const cls _) := a.keys[0]? then some cls else none
  let mut insts : Array (Name × Nat) := #[]
  for (cls, i) in instances do
    insts := insts.push (cls, values.size)
    values := values.push (nonScalar groups[i]!)
  let digests := objDigests values
  let digestAt (i : Nat) : Digest := digests[i]!.getD unvouchedDigest
  return {
    headerDigest := header
    extMods := (modRows.map fun (e, i) => (e, digestAt i)).qsort nameDigestLt
    extDecls := (declRows.map fun (e, n, i) => (e, n, digestAt i)).qsort twoNameDigestLt
    extScopes := (scopeRows.map fun (e, ns, i) => (e, ns, digestAt i)).qsort twoNameDigestLt
    extInsts := insts.map fun (cls, i) => (cls, digestAt i)
    extTrees := (treeRows.map fun (e, kind, rows) => { ext := e, kind, entries := rows.map fun (k, i) =>
      { bucket := k.bucket, path := k.path, names := k.names, tree := k.tree, digest := digestAt i }
      : TreeExport }).qsort (Name.quickLt ·.ext ·.ext)
    ownTheorems := (exactRows.map fun (n, i) => (n, digestAt i)).qsort nameDigestLt }

/-! ## The exported digests (E)

An importer that loads only a `module` file's `.olean` sees its exported view: the kernel constants `mkModuleData`
writes at `OLeanLevel.exported` (`exportedConsts`), the compiler names and entries each table exports at that level
(`exportEntriesFnEx`'s `exported`, opaque where a body is not exported, a `meta` declaration's IR in full) and every
extension's exported entries. The exported digests are computed from exactly that data, and Merkle-closed over the
exported digests of the declarations it names, so they hold nothing absent from the exported view: they change only
when that view does, and so do the bytes of the `.olean` that carries them. -/

/-- The entry of `c` in a payload (`State.importedModuleEntries`), if it has one. -/
private def findIn? (payload : Array (Name × Digest)) (c : Name) : Option Digest :=
  if payload.size ≤ Markers.count then none else
  (·.2) <$> payload.binSearch (c, default) (fun a b => Name.quickLt a.1 b.1) (lo := Markers.count)

/-- Each imported module's exported payload (E), by module index: for a `module` file loaded at the exported level its
`ext` payload, for one loaded with its private part its `extE` payload; empty for a non-module file, which has none.
Private, as it reads them unrecorded, for the usage writer. -/
private def exportedTables (env : Environment) : Array (Array (Name × Digest)) :=
  let s := state env
  let es := (extE.getStateRaw (asyncMode := .mainOnly) env).importedModuleEntries
  let moduleData := env.header.moduleDataSealed.get
  env.header.modules.mapIdx fun i imp =>
    if !(moduleData[i]?.any (·.isModule)) then #[]
    else if imp.importAll then es[i]?.getD #[]
    else s.importedModuleEntries[i]?.getD #[]

/-- The exported digests (E) of the imported `module` file `mod`, without its markers, as the current module loaded
them (`exportedTables`); `none` if it is not imported or carries none. For tests and diagnostics. Records a read of all
imported data (`EnvironmentHeader.moduleData`), of which the digest tables are a function. -/
@[noinline]
def importedExported? (env : Environment) (mod : Name) : Option (Array (Name × Digest)) := do
  let i ← env.getModuleIdx? mod
  guard (env.header.moduleData[i.toNat]?.any (·.isModule))
  let t := (exportedTables env)[i.toNat]?.getD #[]
  guard (t.size > Markers.count)
  return t.extract Markers.count t.size

/-- The private digests (P) of the imported module `mod`, without its markers, if the current module loaded its private
level; `none` otherwise. For tests and diagnostics. Records a read of all imported data (`EnvironmentHeader.moduleData`),
of which the digest tables are a function. -/
@[noinline]
def importedPrivate? (env : Environment) (mod : Name) : Option (Array (Name × Digest)) := do
  let i ← env.getModuleIdx? mod
  guard (env.header.modules[i.toNat]?.any (·.importAll) && env.header.moduleData[i.toNat]?.isSome)
  let t := (state env).importedModuleEntries[i.toNat]?.getD #[]
  guard (t.size > Markers.count)
  return t.extract Markers.count t.size

/-- The exported digest of the imported name `c` (as `State.digestOf` gives its digest at the level its module was
loaded at): its defining module's, and with each other kernel declarer's when it has others. -/
private def exportedDigestOf (env : Environment) (tables : Array (Array (Name × Digest))) (c : Name) :
    Option Digest :=
  let find (i : ModuleIdx) := findIn? (tables[i.toNat]?.getD #[]) c
  let r? := env.getModuleIdxFor? c
  let d? := r?.bind find
  match env.getKernelDeclarersIfOther? c r? with
  | none => d?
  | some ks => some (({} : Enc).opt d? Enc.digest |>.array ks fun e k => e.opt (find k) Enc.digest).finish

/-- The exported nodes a use of the imported name `x` depends on (as `State.usedNodes` at the loaded level). -/
private def exportedUsedNodes (env : Environment) (tables : Array (Array (Name × Digest))) (x : Name) : Array Name :=
  let r? := env.getModuleIdxFor? x
  let o := match r? with
    | some i =>
      let t := tables[i.toNat]?.getD #[]
      if t.size ≤ Markers.count then x else ModuleUsage.ownerOf (fun c => (findIn? t c).isSome) x
    | none => x
  if o != x && (env.getKernelDeclarersIfOther? x r?).isSome then #[o, x] else #[o]

/-- The current module's LCNF base and mono declarations, impure signatures and IR declarations as their tables export
them at the exported level, by name: a declaration that is not public is absent, one whose body is not exported has an
opaque body, a `meta` declaration's IR is whole. -/
private structure ExportedCompiled where
  base : Std.HashMap Name (Compiler.LCNF.Decl .pure) := {}
  mono : Std.HashMap Name (Compiler.LCNF.Decl .pure) := {}
  sigs : Std.HashMap Name (Compiler.LCNF.Signature .impure) := {}
  ir : Std.HashMap Name IR.Decl := {}

/-- `ext`'s entries as `writeModule` exports them at the exported level. -/
private def exportedEntriesOf {α β σ : Type} [Inhabited σ] (ext : PersistentEnvExtension α β σ)
    (env : Environment) : Array α :=
  (ext.exportedEntriesForOutput env).exported

private def ExportedCompiled.ofEnv (env : Environment) : ExportedCompiled where
  base := (exportedEntriesOf Compiler.LCNF.baseExt env).foldl (fun m d => m.insert d.name d) {}
  mono := (exportedEntriesOf Compiler.LCNF.monoExt env).foldl (fun m d => m.insert d.name d) {}
  sigs := (exportedEntriesOf Compiler.LCNF.impureSigExt env).foldl (fun m d => m.insert d.name d) {}
  ir := (exportedEntriesOf IR.declMapExt env).foldl (fun m d => m.insert d.name d) {}

/-- Each name's entries in the own tables (`digestedOwnTables`) at the exported level, as (extension, digest of the
name's entries), and the digest of the whole exported entries of each own table whose entries name no declaration,
which every node's digest takes. An entry's declaration comes from its registration's `entryKey?`, `ownTableKey?`, for
a compiled-cache table `compiledCacheKey?`, and for the instance extension `instanceKey?`. The LCNF and IR declarations
are read per name instead (`ExportedCompiled`), and the module's package is in every node's digest already. A table
none of these keys takes its entries whole, so that every exported entry is in some node's digest. -/
private def exportedOwnRows (exports : Array ExtExport) :
    Std.HashMap Name (Array (Name × Digest)) × Array (Name × Digest) := Id.run do
  let mut values : Array NonScalar := #[]
  let mut keyed : Array (Name × Name × Nat) := #[]
  let mut whole : Array (Name × Nat) := #[]
  for x in exports do
    let ext := x.ext
    unless digestedOwnTables.contains ext.name do continue
    if compiledCodeTables.contains ext.name && !compiledCacheTables.contains ext.name then continue
    if ext.name == mkPrivateNameCore `Lean.Compiler.ModPkgExt `Lean.modPkgExt then continue
    let entries := x.entries.exported
    if entries.isEmpty then continue
    match (ext.entryKey?.map fun k e => some (k e)) <|> ownTableKey? ext.name <|> compiledCacheKey? ext.name <|>
        instanceKey? ext.name with
    | some key =>
      let (indices, groups) := keyedGroups entries key
      for (n, i) in indices do
        keyed := keyed.push (n, ext.name, values.size)
        values := values.push (keyedEntriesValue groups[i]!)
    | none =>
      whole := whole.push (ext.name, values.size)
      values := values.push (nonScalar entries)
  let digests := objDigests values
  let digestAt (i : Nat) : Digest := digests[i]!.getD unvouchedDigest
  let rows := keyed.foldl (init := {}) fun (m : Std.HashMap Name (Array (Name × Digest))) (n, e, i) =>
    m.alter n fun o => some ((o.getD #[]).push (e, digestAt i))
  return (rows, whole.map fun (e, i) => (e, digestAt i))

/-- The exported compiled interface of `x`: its exported LCNF declarations, impure signature and IR declaration (which
give the names they mention), its entries in the own tables at the exported level, and its meta mark. -/
private def exportedCompiledEnc (env : Environment) (ec : ExportedCompiled)
    (rows : Std.HashMap Name (Array (Name × Digest))) (x : Name) (s : CEnc) : CEnc :=
  let s := s.opt (ec.base[x]?) LCNFEnc.decl
  let s := s.opt (ec.mono[x]?) LCNFEnc.decl
  let s := s.opt (ec.sigs[x]?) LCNFEnc.signature
  let s := s.opt (ec.ir[x]?) IREnc.decl
  let rs := rows.getD x #[]
  { s with e := s.e.array rs fun e (n, d) => e.name n |>.digest d } |>.bool (isDeclMeta env x)

/-- A `module` file's nodes at the exported level, as `ownNodes` at the private level: its exported kernel constants
(`consts`), and each compiled name of that level that folds into none of them (`extra`, and the names of its exported
compiled and own-table entries), with every compiled name folded into its owner. A node's local digest covers its
exported kernel data, the axioms its module exports for it, the exported compiled interface of its name and of each
name folded into it (`exportedCompiledEnc`), and the own tables whose entries name no declaration (`whole`). Its refs
are the names
its exported kernel data and compiled entries mention, each mapped to its node, in its module's exported digests
(`tables`) or here. -/
private def exportedNodes (env : Environment) (consts : Array (Name × ConstantInfo × Array Name))
    (ec : ExportedCompiled) (rows : Std.HashMap Name (Array (Name × Digest))) (whole : Array (Name × Digest))
    (extra : Array Name) (tables : Array (Array (Name × Digest))) : Array Node := Id.run do
  let axioms := (storedExportedAxioms? env).getD #[]
  let kernel : Std.HashMap Name (ConstantInfo × Array Name) :=
    consts.foldl (fun m (n, ci, rs) => m.insert n (ci, rs)) {}
  let mut compiled : NameSet := extra.foldl (·.insert ·) {}
  compiled := ec.base.fold (fun s n _ => s.insert n) compiled
  compiled := ec.mono.fold (fun s n _ => s.insert n) compiled
  compiled := ec.sigs.fold (fun s n _ => s.insert n) compiled
  compiled := ec.ir.fold (fun s n _ => s.insert n) compiled
  compiled := rows.fold (fun s n _ => s.insert n) compiled
  let mut folded : Std.HashMap Name (Array Name) := {}
  for x in compiled.toArray do
    unless kernel.contains x do
      folded := folded.alter (ownerOf kernel.contains x) fun o => some ((o.getD #[]).push x)
  let localOwner (x : Name) : Name :=
    if kernel.contains x || folded.contains x then x else ownerOf kernel.contains x
  -- Each base of the module with its derived constants of the module (`derivedBase?`).
  let fwd : Std.HashMap Name (Array Name) := consts.foldl (init := {}) fun m (n, _) =>
    match derivedBase? n with
    | some p => if kernel.contains p then m.alter p fun o => some ((o.getD #[]).push n) else m
    | none => m
  let pkg := env.getModulePackage?
  let names := consts.map (·.1) ++ (folded.toArray.filterMap fun (n, _) => if kernel.contains n then none else some n)
  return names.map fun n => Id.run do
    let k? := kernel[n]?
    let axs? := (axioms.binSearch (n, #[]) (Name.quickLt ·.1 ·.1)).map (·.2)
    let e := ({} : Enc).opt pkg Enc.str |>.opt k? (fun e (ci, _) => e.digest (localHash ci))
      |>.opt axs? (·.array · Enc.name) |>.array whole fun e (x, d) => e.name x |>.digest d
    let mut c : CEnc := { e }
    c := exportedCompiledEnc env ec rows n c
    let fs := (folded.getD n #[]).filter (· != n) |>.qsort Name.quickLt
    c := c.nat fs.size
    for x in fs do
      c := exportedCompiledEnc env ec rows x (c.name x)
    let mentions := (k?.elim #[] (·.2)).foldl (·.insert ·) ((fwd.getD n #[]).foldl (·.insert ·) c.ms)
    let rs : NameSet := mentions.foldl (init := {}) fun rs m =>
      let os := if (env.getModuleIdxFor? m).isSome then exportedUsedNodes env tables m else #[localOwner m]
      os.foldl (fun rs o => if o == n then rs else rs.insert o) rs
    { name := n, localDigest := c.e.finish, refs := rs.toArray.qsort Name.quickLt }

/-- A `module` file's ordered header at the exported level, as importers that load that level read it: as
`ownHeaderDigest`, with its exported kernel constants (`consts`) and compiled names at that level. -/
private def exportedHeaderDigest (env : Environment) (consts : Array (Name × ConstantInfo × Array Name)) : Digest :=
  let e := ({} : Enc).bool env.header.isModule |>.array env.header.imports fun e imp =>
    e.name imp.module |>.bool imp.importAll |>.bool imp.isExported |>.bool imp.isMeta
  let e := consts.foldl (fun (e : Enc) (n, _) => e.u8 1 |>.name n) e
  (e.u8 0 |>.array (irExtraConstNames env .exported) fun e n => e.name n).finish

/-- A `module` file's exported digests, provides, read digests and table record (E), as `setLocalDigests` stores them
for the exported and server parts. -/
private structure ExportedLocal where
  own : Array (Name × Digest)
  provides : Array Name × Array Name
  reads : OwnReadDigests
  table : TableRecord

/-- The current `module` file's `ExportedLocal`, from what `writeModule` exports at the exported level (`exports`). -/
private def exportedLocal (env : Environment) (exports : Array ExtExport) : ExportedLocal :=
  let consts := exportedConsts env
  let provides := exportedProvides env consts
  let tables := exportedTables env
  let (rows, whole) := exportedOwnRows exports
  let nodes := exportedNodes env consts (ExportedCompiled.ofEnv env) rows whole provides.2 tables
  let digestOf := exportedDigestOf env tables
  let own := computeWith nodes digestOf
  let reads := ownReadDigestsAt env exports .exported (own.foldl (·.insert ·.1) {})
    (consts.map fun (n, ci, _) => (n, ci)) (exportedHeaderDigest env consts)
  { own, provides, reads, table := TableRecord.ofExports env own provides.1 digestOf .exported }

/-- Stores `own` (`localDigests env`), the module's `ownProvides` and the digest of those with its `ownIndirect` for
the extensions to export, its read digests and its `TableRecord`; for a `module` file also its exported digests,
provides, read digests and record (`ExportedLocal`), which its exported and server parts carry. Without it, the
`.olean` carries no digests. `env` is the environment the `.olean` is written from: the records hold the entries that
`writeModule` exports from it. Each value is a function of the module's own outputs and of digests its compile read;
the module's `closureDigest` is not among them (`writeUsage`). -/
@[noinline]
def setLocalDigests (env : Environment) (own : Array (Name × Digest)) (provides : Array Name × Array Name)
    (indirect : Array Name) : IO Environment := do
  let exports ← collectExports env
  let s := state env
  let consts := env.checked.get.constants.foldStage2 (fun cs n ci => cs.push (n, ci)) (#[] : Array (Name × ConstantInfo))
  let reads := ownReadDigestsAt env exports .private (own.foldl (·.insert ·.1) {}) consts (ownHeaderDigest env)
  let record := TableRecord.ofExports env own provides.1 (s.digestOf env)
  let exported? := if env.header.isModule then some (exportedLocal env exports) else none
  let payloadE := exported?.map fun x => (x.own, ({ provides := providesDigestOf x.provides indirect } : Markers))
  let env := tableExt.setState env (some (record, exported?.map (·.table)))
  let env := ext.modifyState (asyncMode := .mainOnly) env fun st =>
    { st with
      localDigests? := some (own, { provides := providesDigestOf provides indirect })
      localExported? := payloadE }
  let env := extE.modifyState (asyncMode := .mainOnly) env ({ · with local? := payloadE })
  let env := providesExt.setState env (some (provides, exported?.map (·.provides)))
  let env := extDigestsExt.setState env (some (reads, exported?.map (·.reads)))
  return extDigestsExtE.setState env (exported?.map (·.reads))

/-- Imported module `i`'s `tableDigest` as an importer whose other modules' digests are `digestOf` computes it:
`i`'s kernel constants (`importedKernel`) and digests (`State.findAt?`) come from its `.olean`. Private, for the usage
writer. -/
private def computedTableDigest (env : Environment) (i : ModuleIdx) (digestOf : Name → Option Digest) : Array Digest :=
  tableDigest env i (importedKernel env i) ((state env).findAt? i) digestOf

/-- Whether `digestOf` answers each question of `r` as `r` does. -/
def TableRecord.holds (r : TableRecord) (digestOf : Name → Option Digest) : Bool :=
  r.digests.all fun (n, d) => digestOf n == d

/-- `computedTableDigest env i digestOf`: module `i`'s stored parts if its record holds (`TableRecord.holds`), which
then are that value (`tableDigestM` reads the same entries, kernel constants and digests and gets the same answers),
and computed otherwise. Private, for the usage writer. -/
private def importedTableDigest (env : Environment) (i : ModuleIdx) (digestOf : Name → Option Digest) :
    Array Digest :=
  match tableRecord? env i with
  | some r => if r.holds digestOf then r.parts else computedTableDigest env i digestOf
  | none => computedTableDigest env i digestOf

/-- A name's identity in a module's `.resolved` sidecar (`encodeResolved`): the digest of its canonical encoding,
`(({} : Enc).name n).finish`, computed natively without building the buffer (`src/library/usage_digest.cpp`). Lean's
writer and Lake's check (`ResolvedTable.providerUnchanged`) both call it. -/
@[extern "lean_usage_resolved_id"]
opaque resolvedId (n : @& Name) : Digest

/-- The modules of the import closure of a module whose imports are `roots`, in the order in which `importModules` adds
them (`EnvironmentHeader.moduleNames`): each module after its own imports (`importsOf`), once. -/
private def closureOrder (roots : Array Name) (importsOf : Name → Array Name) : Array Name := Id.run do
  let mut entered : NameHashSet := {}
  let mut out : Array Name := #[]
  for r in roots do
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

/-- A closure digest (`closureDigest`) of the modules `order` in import order, each with the digest of its cross-module
compiler tables (`tableOf`, `none` for one without digests), and of `table`, the module's own. -/
private def closureOf (order : Array Name) (tableOf : Name → Option Digest) (table : Digest) : Digest :=
  (({} : Enc).array order fun e m => e.name m |>.opt (tableOf m) Enc.digest) |>.digest table |>.finish

/-- The parts of a closure digest (`closureOf`), so that a decision can tell which changed (LINUX-4034): the order of
the closure's modules alone, and, apart from the order, one digest per table part (`tableParts`), each over the
closure's modules by name, sorted, with their digest of that part (`tablePartsOf`, `none` for a module without
digests), and the module's own part (`table`). A reordering changes the first alone; a changed entry of one table that
table's digest alone; a module that joins or leaves the closure all of them. No decision rests on the parts: Lake
compiles or keeps on the ordered closure digest (`closureOf`, Lake's `closureHash`), and the parts only name which part
of a changed closure changed (`UsageDecide.closureCause`), so two closures that differ in order alone have equal table
parts. Each module stands in the parts as its `resolvedId`, computed once, so that a part costs each module 33 bytes of
its buffer and no encoding of the module's name. -/
private def closurePartsOf (order : Array Name) (tablePartsOf : Name → Option (Array Digest)) (table : Array Digest) :
    Digest × Array Digest :=
  let rows := order.map fun m => (m, resolvedId m, tablePartsOf m)
  let sorted := rows.qsort (Name.quickLt ·.1 ·.1)
  ((({} : Enc).array rows fun e (_, id, _) => e.digest id).finish,
   tableParts.mapIdx fun k _ =>
     (({} : Enc).array sorted (fun e (_, id, ps) => e.digest id |>.opt (ps.bind (·[k]?)) Enc.digest)
       |>.opt table[k]? Enc.digest).finish)

/-- The closure digests (`closureDigest`) that the current module computes from the imported `.olean` files. -/
private structure ImportClosures where
  /-- The table parts of each imported module (`importedTableDigest`, answered by the current module's resolver), if
  its `.olean` carries digests. -/
  tableParts : Std.HashMap Name (Array Digest)
  /-- The digest of each imported module's cross-module compiler tables (`tablesDigest` of its parts). -/
  tables : Std.HashMap Name Digest
  /-- The closure digest of each direct import that is not a `module` file and whose `.olean` carries digests. -/
  direct : Std.HashMap Name Digest

/-- The closure digests of the current module's imports (`ImportClosures`), from the imported `.olean` files: each
module's imports (`ModuleData.imports`) give a direct import's closure in its own import order (`closureOrder`), and
each module's tables are digested once. A `module` file's closure is left out: an importer at the private level loads
modules that the `module` file's own import does not, and Lake pins its bytes (`modsysHash`). Private, as it reads
the imported modules' headers and tables unrecorded, for the usage writer. -/
private def importClosures (env : Environment) (digestOf : Name → Option Digest) : ImportClosures := Id.run do
  let s := state env
  -- once, unrecorded: the imported modules' own headers
  let moduleData := env.header.moduleDataSealed.get
  let mut tableParts : Std.HashMap Name (Array Digest) := {}
  for (m, i) in env.header.moduleNames.zipIdx do
    if s.hasEntries i then tableParts := tableParts.insert m (importedTableDigest env i digestOf)
  let tables : Std.HashMap Name Digest := tableParts.fold (init := {}) fun t m ps => t.insert m (tablesDigest ps)
  let importsOf (m : Name) : Array Name :=
    match (env.getModuleIdx? m).bind (moduleData[·.toNat]?) with
    | some d => d.imports.map (·.module)
    | none => #[]
  let mut direct : Std.HashMap Name Digest := {}
  unless env.header.isModule do
    for imp in env.header.imports do
      let m := imp.module
      let some table := tables[m]? | continue
      let some i := env.getModuleIdx? m | continue
      if (moduleData[i.toNat]?).any (·.isModule) || direct.contains m then continue
      let order := closureOrder (importsOf m) importsOf
      direct := direct.insert m (closureOf order (tables[·]?) table)
  return { tableParts, tables, direct }

/-- A digest of the module's import closure: its modules in import order (`env.header.moduleNames`, the order in which
every compiler table applies its entries, so that the last import wins where entries conflict), each with the digest
of its cross-module compiler tables if it carries digests, and the module's own (`table`, its `TableRecord.digest`,
which `importedTableDigest` gives an importer whose resolver answers the record's questions alike). Importers compare
it through Lake's `closureHash`, so a change to any module's tables, or to the import order, rebuilds every module
downstream; an import that leaves the order unchanged changes nothing. It is in the `.usage` alone (`writeUsage`),
never in the `.olean`: so a module whose reads are unchanged has the `.olean` a fresh compile writes, whatever changed
in the tables of modules it did not read. A direct import's closure digest as `importClosures` computes it is what that
module's own `.usage` records when the `.olean` files are the ones it compiled against, unless the two resolvers
answer a question of a table apart. -/
private def closureDigest (env : Environment) (closures : ImportClosures) (table : Digest) : Digest :=
  closureOf env.header.moduleNames (closures.tables[·]?) table

/-- The imported modules whose `.olean` carries digests (`State.hasEntries`), sorted, each with the digest of the
names it provides (`State.importedProvides?`). -/
private def digestedModules (env : Environment) : Array (Name × Digest) :=
  let s := state env
  env.header.moduleNames.zipIdx.filterMap (fun (m, i) => (m, ·) <$> s.importedProvides? i)
    |>.qsort (Name.quickLt ·.1 ·.1)

/-- Each distinct name of `provides`, a module's `ownProvides` (each array sorted by `Name.quickLt`), with its
`resolvedId` and the nonzero kinds under which `provides` lists it (`kindsIn`). -/
def providedIds (provides : Array Name × Array Name) : Array (Digest × UInt8) := Id.run do
  let (kernel, extra) := provides
  let mut out := Array.emptyWithCapacity (kernel.size + extra.size)
  for i in [0:kernel.size] do
    let n := kernel[i]!
    unless i > 0 && kernel[i - 1]! == n do
      out := out.push (resolvedId n, kindsIn kernel extra n)
  for i in [0:extra.size] do
    let n := extra[i]!
    unless (i > 0 && extra[i - 1]! == n) || kernel.binSearchContains n Name.quickLt do
      out := out.push (resolvedId n, extraKind)
  return out

/-- One entry of a `.resolved` group: a name's `resolvedId` (`hi`, `lo`, as `Digest`) and its kinds, unboxed so that a
group sorts without following a pointer per comparison. -/
structure ResolvedEntry where
  hi : UInt64
  lo : UInt64
  kinds : UInt8
  deriving BEq, Inhabited

/-- Name `n`'s entry with kinds `k`. -/
def ResolvedEntry.ofName (n : Name) (k : UInt8) : ResolvedEntry :=
  let d := resolvedId n
  ⟨d.hi, d.lo, k⟩

/-- The order of `.resolved` entries: by identity (`Digest.lt`), then kinds. Two entries of one group share an identity
only through a collision, which `ResolvedTable.decode?` rejects; ordering by kinds too makes their bytes canonical. -/
@[inline] def ResolvedEntry.lt (a b : ResolvedEntry) : Bool :=
  a.hi < b.hi || (a.hi == b.hi && (a.lo < b.lo || (a.lo == b.lo && a.kinds < b.kinds)))

/-- `names` grouped by the module the resolver maps each to (`Environment.getModuleIdxFor?`; `none`: the current
module, or no module), each with the kinds under which that module provides it (`kindsIn` of its
`importedOwnProvides`; `0` for `none` and for a module without digests). The `none` group comes first, then the
modules by name, each group's entries by `ResolvedEntry.lt`: an order of the names alone, whatever order the set
holds them in. -/
private def resolvedGroups (env : Environment) (names : NameHashSet) : Array (Option Name × Array ResolvedEntry) := Id.run do
  -- Index 0 holds the `none` group, index `i + 1` module `i`'s.
  let byMod := (names : Std.HashSet Name).fold
    (init := Array.replicate (env.header.moduleNames.size + 1) (#[] : Array Name))
    fun g n => g.modify ((env.getModuleIdxFor? n).elim 0 (·.toNat + 1)) (·.push n)
  let mut mods := #[]
  for k in [1:byMod.size] do
    let ns := byMod[k]!
    unless ns.isEmpty do
      let (kernel, extra) := importedOwnProvides env (k - 1 : Nat)
      let es := if kernel.isEmpty && extra.isEmpty then ns.map (ResolvedEntry.ofName · 0) else
        ns.map fun n => ResolvedEntry.ofName n (kindsIn kernel extra n)
      mods := mods.push (env.header.moduleNames[k - 1]!, es.qsort ResolvedEntry.lt)
  let groups := (mods.qsort (Name.quickLt ·.1 ·.1)).map fun (m, es) => (some m, es)
  let own := byMod[0]!
  return if own.isEmpty then groups else
    #[(none, (own.map (ResolvedEntry.ofName · 0)).qsort ResolvedEntry.lt)] ++ groups

/-- The bytes of a module's `.resolved` sidecar, from its `resolvedGroups`: the groups (`Enc.array`), each its module
(`Enc.opt`, `Enc.name`) and its entries (`Enc.array`), each its name's `resolvedId` (`Enc.digest`: `hi`, then `lo`) and
its kinds (`Enc.u8`). Read by `ResolvedTable.decode?`. -/
def encodeResolved (groups : Array (Option Name × Array ResolvedEntry)) : ByteArray :=
  (({} : Enc).array groups fun e (m?, es) =>
    e.opt m? Enc.name |>.array es fun e x => e.u64 x.hi |>.u64 x.lo |>.u8 x.kinds).buf

/-- A module's `.resolved` sidecar as Lake reads it (`ResolvedTable.decode?`): its `resolvedGroups`, each name by its
`resolvedId`. -/
structure ResolvedTable where
  /-- Each group's module (`none`: the module itself, or no module), in sidecar order. -/
  modules : Array (Option Name)
  /-- Per group, how many of its entries have nonzero kinds. -/
  provided : Array Nat
  /-- Each entry's name identity, with the index of its group in `modules` and its kinds. -/
  entries : Std.HashMap Digest (Nat × UInt8)

namespace ResolvedTable

/-- A position in the bytes `decode?` reads. -/
private abbrev DecM := StateT Nat (Except String)

private def u8 (b : ByteArray) : DecM UInt8 := do
  let i ← get
  unless i < b.size do throw "truncated"
  set (i + 1)
  return b[i]!

/-- The eight bytes of `b` from `i`, little-endian (`Enc.u64`); the caller checks that they exist. -/
@[inline] private def u64At (b : ByteArray) (i : Nat) : UInt64 :=
  b[i]!.toUInt64 ||| (b[i + 1]!.toUInt64 <<< 8) ||| (b[i + 2]!.toUInt64 <<< 16) ||| (b[i + 3]!.toUInt64 <<< 24) |||
    (b[i + 4]!.toUInt64 <<< 32) ||| (b[i + 5]!.toUInt64 <<< 40) ||| (b[i + 6]!.toUInt64 <<< 48) |||
    (b[i + 7]!.toUInt64 <<< 56)

/-- `Enc.u64`: little-endian. -/
private def u64 (b : ByteArray) : DecM UInt64 := do
  let i ← get
  unless i + 8 ≤ b.size do throw "truncated"
  set (i + 8)
  return u64At b i

private def str (b : ByteArray) : DecM String := do
  let n := (← u64 b).toNat
  let i ← get
  unless i + n ≤ b.size do throw "truncated"
  set (i + n)
  match String.fromUTF8? (b.extract i (i + n)) with
  | some s => return s
  | none => throw "a string is not UTF-8"

/-- `Enc.nat`: the decimal digits `toString` writes. -/
private def nat (b : ByteArray) : DecM Nat := do
  let s ← str b
  match s.toNat? with
  | some n => if toString n == s then return n else throw s!"expected a natural number, got {s}"
  | none => throw s!"expected a natural number, got {s}"

private def name (b : ByteArray) : DecM Name := do
  let mut n := Name.anonymous
  for _ in [0:(← nat b)] do
    match ← u8 b with
    | 1 => n := .str n (← str b)
    | 2 => n := .num n (← nat b)
    | t => throw s!"unknown name component tag {t}"
  return n

/-- `count` entries of group `g` from position `i` (each `Enc.u64` `hi` and `lo`, then `Enc.u8` kinds: 17 bytes) added
to `entries`, with `live` raised by each entry with nonzero kinds, and the position after them: one group's entries as
`decodeM` reads them, in the same order and with the same failures, by position, without a state per entry. -/
private def entriesAt (b : ByteArray) (g : Nat) :
    Nat → Nat → Nat → Std.HashMap Digest (Nat × UInt8) → Except String (Std.HashMap Digest (Nat × UInt8) × Nat × Nat)
  | 0, i, live, entries => .ok (entries, live, i)
  | count + 1, i, live, entries =>
    if i + 17 ≤ b.size then
      let d : Digest := ⟨u64At b i, u64At b (i + 8)⟩
      let k := b[i + 16]!
      match entries.containsThenInsert d (g, k) with
      | (true, _) => .error s!"two entries of the identity {d.hex}"
      | (false, entries) => entriesAt b g count (i + 17) (if k != 0 then live + 1 else live) entries
    else .error "truncated"

private def decodeM (bytes : ByteArray) : DecM ResolvedTable := do
  let mut modules := #[]
  let mut provided := #[]
  -- each entry takes 17 bytes, so this is room for every entry the bytes can hold
  let mut entries : Std.HashMap Digest (Nat × UInt8) := Std.HashMap.emptyWithCapacity (bytes.size / 17)
  let mut seen : Std.HashSet (Option Name) := {}
  for _ in [0:(← nat bytes)] do
    let m? ← match ← u8 bytes with
      | 0 => pure none
      | 1 => some <$> name bytes
      | t => throw s!"unknown option tag {t}"
    if seen.contains m? then throw s!"two groups of the module {m?}"
    seen := seen.insert m?
    let g := modules.size
    let count ← nat bytes
    let (es, live, i) ← (entriesAt bytes g count (← get) 0 entries : Except String _)
    set i
    entries := es
    modules := modules.push m?
    provided := provided.push live
  unless (← get) == bytes.size do throw "trailing bytes"
  return { modules, provided, entries }

/-- Reads the bytes `encodeResolved` writes. Fails on any other bytes, and if two groups have one module or two entries
one identity, which `resolvedGroups` never writes: each name is in one group. -/
def decode? (bytes : ByteArray) : Except String ResolvedTable :=
  (decodeM bytes).run' 0

/--
Whether module `m`, whose provides changed, still resolves every name of the table as the compile saw it: each name
recorded under `m` is provided by `m` with the recorded kinds, and each name recorded under another module or under
none is not provided by `m`, except as a kernel constant alone when the compile depended on `m`'s copy (`declared`:
the names `used` lists under `m`). `ids` is `providedIds` of `m`'s current `ownProvides`. Lean recorded each name `n`
once (`resolvedGroups`), under the module `g` the resolver mapped it to, with the kinds `k` under which `g` provided
it.

This is the check `∀ (n, g, k) recorded, kindsIn m n = if g = m then k else 0 ∨ (g ≠ m ∧ kindsIn m n = kernelKind ∧
n ∈ declared)`, inverted so that it walks `m`'s names instead of every recorded one. Let `P` be the distinct names `m`
provides under nonzero kinds (`ids`); every other name has `kindsIn m n = 0`. The walk fails on an `n ∈ P` recorded
under another group (the check demands `kindsIn m n = 0` there) unless `n` is provided as a kernel constant alone and
is in `declared`, or recorded under `m` with `k ≠ kindsIn m n`, which also covers an entry of `m` with `k = 0`;
otherwise it counts the entries of `m` matched. The names of `P` are distinct and each identity is one entry, so the
matched entries are distinct, all of `m` with `k ≠ 0`, and `found = provided[m]` holds exactly when every entry of
`m` with `k ≠ 0` has its name in `P` with kinds `k`. Together these are the check: an entry of another group must
have its name outside `P` or be exempt, an entry of `m` with `k = 0` must have its name outside `P`, and an entry of
`m` with `k ≠ 0` inside it with kinds `k`.

Names are compared by `resolvedId`, a 128-bit truncated SHA-256 of the injective `Enc.name`: the construction of every
other usage digest (a declaration's digest, `moduleDigest`, `providesDigest`), so two names share an identity only
through a collision that would hide a change behind any of those as well. Two recorded names sharing one fail
`decode?`.
-/
def providerUnchanged (t : ResolvedTable) (m : Name) (ids : Array (Digest × UInt8)) (declared : Array Name) :
    Bool := Id.run do
  let g? := t.modules.findIdx? (· == some m)
  let declaredIds : Std.HashSet Digest := declared.foldl (·.insert <| resolvedId ·) {}
  let mut found := 0
  for (d, k) in ids do
    if let some (g, k') := t.entries[d]? then
      if some g == g? then
        unless k' == k do return false
        found := found + 1
      else
        unless k == kernelKind && declaredIds.contains d do return false
  return found == g?.elim 0 (t.provided[·]!)

end ResolvedTable

set_option compiler.ignoreBorrowAnnotation true in
/-- `Compiler.LCNF.Specialize.specCacheEntries`, private to its module so that only the usage data reads the cache
without recording a lookup. -/
@[extern "lean_spec_cache_entries"]
private opaque specCacheEntries (env : Environment) (i? : Option ModuleIdx) : Array (Expr × Name)

set_option compiler.ignoreBorrowAnnotation true in
/-- `Compiler.LCNF.Specialize.specCacheExportedEntries`, private to its module as `specCacheEntries` is. -/
@[extern "lean_spec_cache_exported_entries"]
private opaque specCacheExportedEntries (env : Environment) : Array (Expr × Name)

/-- A specialization-cache key's identity in the usage data: a digest of exactly what the cache's key equality,
`Expr.eqv`, compares (`BinderMode.none`, `MDataMode.eqv`). It must be neither coarser nor finer: two keys the
cache tells apart sharing an identity let one key's providers stand for the other's, so that a lookup turning from
a miss into a hit goes unseen, and one key with two identities hides a provider. -/
def specKeyDigest (key : Expr) : Digest := exprDigest .none .eqv key

/-- One module's specialization-cache entries (oldest first) as its `specKeys`: each key's identity with the
specialization of its last entry, the one the cache keeps (`Specialize.addEntry` replaces), in no particular order. -/
def specKeysOf (entries : Array (Expr × Name)) : Array (Digest × Name) :=
  let last : Std.HashMap Digest Name := entries.foldl (fun m (k, n) => m.insert (specKeyDigest k) n) {}
  last.toArray

/-- For each key identity in `keys`, a digest of its providers: the modules in `modules`, given with their
`specKeys` (`specKeysOf`), that map the key, each with the specialization it maps the key to, listed by module
name. The provider that wins is the last one in import order, which `closureDigest` pins, so an unchanged digest
resolves the key to the same specialization. Lean computes these when it writes a module's `.usage`
(`specLookups`) and Lake recomputes them from the closure's `.usage` files (`UsageSidecar.specProvidersUnchanged`),
so both sides group providers alike. -/
def specProviders (keys : Array Digest) (modules : Array (Name × Array (Digest × Name))) :
    Array (Digest × Digest) := Id.run do
  let wanted : Std.HashSet Digest := keys.foldl (·.insert ·) {}
  let mut providers : Std.HashMap Digest (Array (Name × Name)) := {}
  for (m, ks) in modules do
    for (k, n) in ks do
      if wanted.contains k then providers := providers.alter k fun o => some ((o.getD #[]).push (m, n))
  return keys.map fun k =>
    let ps := (providers.getD k #[]).qsort (Name.quickLt ·.1 ·.1)
    (k, (({} : Enc).array ps fun e (m, n) => e.name m |>.name n).finish)

/-- The specialization-cache keys the current module created (its own cache entries, `specKeysOf`), sorted: what
importers' `specLookups` are checked against. -/
private def ownSpecKeys (env : Environment) : Array (Digest × Name) :=
  (specKeysOf (specCacheEntries env none)).qsort (·.1.lt ·.1)

/-- The specialization-cache keys a `module` file's exported level gives its importers there, as `ownSpecKeys`: from the
entries the cache exports at that level. -/
private def exportedSpecKeys (env : Environment) : Array (Digest × Name) :=
  (specKeysOf (specCacheExportedEntries env)).qsort (·.1.lt ·.1)

/-- For each key the current module looked up in the specialization cache (`lookups`), deduplicated and sorted,
its providers among the imported modules with digests at the level the module loaded them (`specProviders`); Lake
rebuilds the module when one of these changes. Providers in modules without digests (the toolchain) are pinned by the
Lean githash. -/
private def specLookups (env : Environment) (lookups : Array Expr) : Array (Digest × Digest) :=
  let keys := (lookups.foldl (·.insert <| specKeyDigest ·) ({} : Std.HashSet Digest)).toArray.qsort Digest.lt
  if keys.isEmpty then #[] else
  let s := state env
  specProviders keys <| env.header.moduleNames.zipIdx.filterMap fun (m, i) =>
    if s.hasEntries i then some (m, specKeysOf (specCacheEntries env (some i))) else none

/-- The format version of the `.usage` sidecar and of its `.resolved` sidecar; Lake reads a sidecar of any other
version as absent. 21 adds `sealedReads` and `sealedReadsComplete` (`writeUsage`): the readers past the seal that
the compile named, and whether its record holds every read. 23 holds those and the fields of a `module` file's records
(`exported`, `closureFlat`, `table` and the readers' exported-view reads, which the module-file branch wrote as 22).
24 adds `recorderHeapFailure` (`writeUsage`): why a compile whose recorder heap could not be reserved recorded no
reads; it is above every number the fork's branches and the release integration write. 30 (LINUX-4034) adds `treeWhole` (each
indexed extension read whole, with why: `WholeCause`) and `uncovered` (the writer's self-check misses,
`TreeUncovered`), both empty until a finer key records reads by key; `extraUses` (why each extra module was used:
machinery, one declaration's data, an attribute given to it, or compiler code); and `wholeConstructs` (the syntax kind
of the construct that made each whole read of the name map or of a header). 31 adds what tells a decision which part of
a read changed: `closureParts` and `importedClosureParts` (a closure's order apart from its tables), `ownParts` and
`usedParts` (each constant's statement and unfolding status, `constParts`), and `usedBodyReads` with
`usedBodyRecorders` (the used constants whose body a recorder saw read, and which body-read recorders were on). 32
(Key 2) adds `extTrees`, `readTrees` and `treeQueries`: an indexed extension read by key is recorded by the queries made
of each of its trees, beside the whole digest. 33 adds `recorderHeapFailure` (`writeUsage`): why a compile whose
recorder heap could not be reserved recorded no reads (24 on the release line). 34 adds `librarySimprocs`: each simproc
of a library that ran in a keyed simp call, with its module, which a decision of the cause `library-simproc` names. 35
drops `importedClosureParts`: Lake folds each direct import's parts from that import's own record (`closureParts`),
which the key's closure check binds to the closure the compile imported, so a compile no longer computes them once per
direct import. -/
def usageVersion : Nat := 35

/-- The reads of imports that the process recorded (`Lean.foundNames` and the other recorders of
`Lean.Util.UsedByChecks`), taken by `writeUsage` before its own bookkeeping, so that no read the writer makes reaches the
usage data. -/
private structure ReadSnapshot where
  found : Array Name
  foundAll : Bool
  decls : Array (Name × Name)
  modules : Array (Name × Name)
  states : Array Name
  scopes : Array (Name × Name)
  instances : Array Name
  headers : Array Name
  /-- The discrimination-tree queries, root-bucket reads and returned entries, each `[tree, kind, words...]`
  (`Lean.usageTreeQueries`). -/
  treeQueries : Array (Array UInt64)
  /-- Whether the recorder kept every distinct query (`Lean.usageTreeComplete`). -/
  treeComplete : Bool
  /-- The indexed extensions read by key, and the simprocs that ran (`Lean.usageTreeKeyed`). -/
  treeKeyed : Array Name
  treeSimprocs : Array Name
  /-- The hashes of the names asked about and of the grind symbols found (`Lean.usageTreeNames`). -/
  treeNames : Array UInt64
  treeSymbols : Array UInt64

private def ReadSnapshot.take : BaseIO ReadSnapshot := do
  return {
    found := (← Lean.foundNames)
    foundAll := (← Lean.foundAll)
    decls := (← usageReadDecls)
    modules := (← usageReadModules)
    states := (← usageReadStates)
    scopes := (← usageReadScopes)
    instances := (← usageReadInstances)
    headers := (← usageReadHeaders)
    treeQueries := (← usageTreeQueries)
    treeComplete := (← usageTreeComplete)
    treeKeyed := (← usageTreeKeyed 0)
    treeSimprocs := (← usageTreeKeyed 1)
    treeNames := (← usageTreeNames 0)
    treeSymbols := (← usageTreeNames 1) }

private structure ReadDigests where
  found : Array (Name × Name × Digest) := #[]
  foundAll : Option Digest := none
  readDecls : Array (Name × Name × Name × Digest) := #[]
  readModules : Array (Name × Name × Digest) := #[]
  readScopes : Array (Name × Name × Digest) := #[]
  readStates : Array (Name × Digest) := #[]
  readInstances : Array (Name × Digest) := #[]
  readHeaders : Array (Name × Digest) := #[]
  /-- Per trie of each indexed extension read by key (`TreeRead`). -/
  readTrees : Array TreeRead := #[]
  treeQueries : TreeQueries := {}
  /-- The writer's self-check misses (`TreeUncovered`): each makes its extension a whole read (`readStates`). -/
  uncovered : Array TreeUncovered := #[]
  /-- Each indexed extension read whole, with why (`WholeCause`), sorted by extension. -/
  treeWhole : Array (Name × WholeCause) := #[]
  /-- Each simproc of a library that ran in a keyed simp call (the cause `WholeCause.librarySimproc`), with its module,
  sorted by `Name.cmp` of the simproc. -/
  librarySimprocs : Array (Name × Name) := #[]
  complete : Bool := true

private def threeNameDigestLt (a b : Name × Name × Name × Digest) : Bool :=
  Name.quickLt a.1 b.1 || (a.1 == b.1 &&
    (Name.quickLt a.2.1 b.2.1 || (a.2.1 == b.2.1 && Name.quickLt a.2.2.1 b.2.2.1)))

register_builtin_option usage.referenceWalkBudget : Nat := {
  defValue := 262144
  descr    := "number of subterms that the usage writer's walk of the kernel references of a module's used \
    constants visits at most; a by-name read that the walk has not reached by then stays recorded"
}

/-- The names of `targets` that the kernel references of `roots` reach within `budget` visited subterms. A reached
imported constant with a digest leads on to the constants of its type and value (`ConstantInfo.getUsedConstantsAsSet`),
its inductive's block, its constructor's inductive, and its recursor rules' constructors and right-hand sides: part of
its `refs`, whose digests its own digest covers. A constant without a digest in its first declaring module leads
nowhere, since no digest covers its references. Provider lookups are unrecorded, so the walk records no resolved name.
The walk goes breadth first from `roots`, in their order, and visits each subterm once (`ConstWalker`); the imported
constants of `env` hold every term it walks. It stops once every target is reached, or once it has visited `budget`
subterms: a count, not a time, so that the result does not depend on the machine's load. A target it has not reached
then stays in `found` (`readDigests`). -/
private def reachedByRefs (env : Environment) (s : State) (roots : NameSet) (targets : NameHashSet) (budget : Nat) :
    BaseIO NameHashSet := do
  let mut left := (targets : Std.HashSet Name).size
  if left == 0 then return {}
  let w ← ConstWalker.new
  let mut met := 0
  let mut seen : NameHashSet := {}
  let mut queue : Array Name := #[]
  for r in roots do
    seen := seen.insert r
    queue := queue.push r
  let mut next := 0
  let mut reached : NameHashSet := {}
  while left > 0 do
    let some n := queue[next]? | break
    next := next + 1
    let some (ci, i) := env.findImportedUnrecorded? n | continue
    unless (s.findAt? i n).isSome do continue
    let mut complete ← w.walkWithin ci.type budget
    if complete then
      if let some v := ci.value? (allowOpaque := true) then complete ← w.walkWithin v budget
    let direct : Array Name := match ci with
      | .inductInfo i => i.all.toArray
      | .ctorInfo k => #[k.induct]
      | .recInfo r => r.rules.foldl (·.push ·.ctor) r.all.toArray
      | _ => #[]
    if let .recInfo r := ci then
      if complete then complete ← r.rules.allM (w.walkWithin ·.rhs budget)
    let new ← w.namesFrom met
    met := met + new.size
    for m in direct ++ new do
      if seen.contains m then continue
      seen := seen.insert m
      queue := queue.push m
      if targets.contains m then
        reached := reached.insert m
        left := left - 1
    unless complete do break
  return reached

/-- `rows` with the rows of `modules` (`rowsOf`, keyed by `row`), in their order, appended to each key it holds: a
module adds `(module, digest)` from its first row for the key. One pass over `modules`, whatever the number of keys; a
reader of a key records `readClosureDigest` of the key's rows. `modules` names each module once. -/
@[specialize] def addKeyedRows {α β κ : Type} [BEq κ] [Hashable κ] (modules : Array (Name × α))
    (rowsOf : α → Array β) (row : β → κ × Digest) (rows : Std.HashMap κ (Array (Name × Digest))) :
    Std.HashMap κ (Array (Name × Digest)) :=
  if rows.isEmpty then rows else
  modules.foldl (init := rows) fun rows (m, a) =>
    (rowsOf a).foldl (init := rows) fun rows r =>
      let (k, d) := row r
      rows.modify k fun ms => if ms.back?.any (·.1 == m) then ms else ms.push (m, d)

/-- The digests of the reads in `reads`, the snapshot `writeUsage` took after exporters, deferred-value forcing and
module serialization. All probes here are unrecorded: they do not turn the writer's own bookkeeping into a module's
imported reads. -/
private def readDigests (env : Environment) (reads : ReadSnapshot) (used : Array (Name × Array (Name × Digest)))
    (opts : Options) : IO ReadDigests := do
  let s := state env
  let exts ← persistentEnvExtensionsRef.get
  let mut out : ReadDigests := {}
  let modules := env.header.moduleNames.zipIdx.filter fun (_, i) => s.hasEntries i
  -- module `i` carries digests (`s.hasEntries i`) at each call
  let importedAt? (i : ModuleIdx) : Option ImportReadDigests := (extDigestsExt.getModuleEntriesRaw env i)[0]?
  let mut imported : Array (Name × ImportReadDigests) := #[]
  for (m, i) in modules do
    match importedAt? i with
    | some d => imported := imported.push (m, d)
    | none => out := { out with complete := false }
  let usedNames := used.foldl (fun ns (_, cs) => cs.foldl (fun ns (n, _) => ns.insert n) ns)
    ({} : NameSet)
  let mut found : NameMap (NameMap (Digest × Option Digest)) := {}
  let mut targets : NameHashSet := {}
  for n in reads.found do
    for owner in s.usedNodes env n do
      let r? := env.getModuleIdxFor? owner
      let indices := r?.toArray ++ (env.getKernelDeclarersIfOther? owner r?).getD #[]
      for i in indices do
        if let some d := s.findAt? i owner then
          let m := env.header.moduleNames[i]!
          -- `ownTheorems` is written sorted by name, each name once
          let exact := (importedAt? i).bind fun ds =>
            (ds.ownTheorems.binSearch (owner, default) nameDigestLt).map (·.2)
          let cs := (found.find? m).getD {}
          found := found.insert m (cs.insert owner (d, exact))
          unless usedNames.contains owner do targets := targets.insert owner
  -- A name `used` holds, or one the kernel references of a `used` node reach, changes that node's digest, which `used`
  -- checks; its row keeps only what that semantic digest leaves out, its exact row (`exactReadDigest`), if it has one.
  -- Not for a name of a `module` file: its digests describe one view (exported or private) and a covering node's
  -- Merkle edges were computed in the view its own module saw, which need not be the view of the read, so such a row
  -- stays whole.
  let covered ← profileitIO "usage reference closure" opts
    (reachedByRefs env s usedNames targets (usage.referenceWalkBudget.get opts) : IO NameHashSet)
  let moduleData := env.header.moduleDataSealed.get
  let moduleFiles : NameSet := env.header.moduleNames.zipIdx.foldl (init := {}) fun ms (m, i) =>
    if moduleData[i]?.any (·.isModule) then ms.insert m else ms
  let row (m n : Name) (d : Digest) (exact : Option Digest) : Option (Name × Name × Digest) :=
    if (usedNames.contains n || covered.contains n) && !moduleFiles.contains m then
      exact.map fun e => (m, n, exactReadDigest e)
    else some (m, n, kernelReadDigest d exact)
  out := { out with found := found.toArray.flatMap fun (m, cs) => cs.toArray.filterMap fun (n, d, e) => row m n d e }
  if reads.foundAll then
    out := { out with foundAll := some <| readClosureDigest <| imported.filterMap fun (m, ds) => do
      let i ← env.getModuleIdx? m
      let d ← s.importedModuleDigest? i
      return (m, kernelModuleReadDigest d ds.ownTheorems) }
  let mut entryIndexes : Std.HashMap (Name × ModuleIdx) (NameMap Nat × Array (Array EnvExtensionEntry)) := {}
  -- A declaration read of an extension whose policy is not declaration-keyed (`ImportReadPolicy.declKeyed`, which a
  -- registration keeps only where the toolchain built its functions) has no declaration row in the declaring module's
  -- record: it is recorded as a read of that module's whole array of the extension, the row the module writes
  -- (`moduleEntries`), or, where it writes none, leaves the record incomplete (LINUX-2693).
  let mut declModules : Array (Name × Name) := #[]
  for (extName, n) in reads.decls do
    let some i := env.getModuleIdxFor? n | continue
    unless s.hasEntries i do continue
    unless entryIndexes.contains (extName, i) do
      let some ext := exts.find? (·.name == extName) | out := { out with complete := false }; continue
      unless ext.usagePolicy.declKeyed do
        if ext.usagePolicy.moduleEntries then
          declModules := declModules.push (extName, env.header.moduleNames[i]!)
        else
          out := { out with complete := false }
        continue
      let some key := ext.entryKey? | out := { out with complete := false }; continue
      -- Only entries actually read are digested.
      let index := keyedGroups (ext.getModuleEntriesRaw env i) fun e => some (key e)
      entryIndexes := entryIndexes.insert (extName, i) index
    let entries := entryIndexes[(extName, i)]?.bind fun (indices, groups) => (indices.find? n).map (groups[·]!)
    let d := entries.elim absentEntryDigest (fun es => entryDigest (keyedEntriesValue es))
    out := { out with readDecls := out.readDecls.push (extName, env.header.moduleNames[i]!, n, d) }
  -- No module row describes the usage writer's own tables, which it fills after `ownReadDigestsAt`; `ModuleData.entries`
  -- does not record them, as the module data `EnvironmentHeader.moduleData` records covers them. A read of one through a
  -- generic accessor (`getModuleEntries`, `EnvExtension.getState`) records the table alone, so it is unvouched.
  let ownTables := #[ext.name, extE.name, providesExt.name, tableExt.name, extDigestsExt.name, extDigestsExtE.name]
  let moduleReads := declModules.foldl (init := reads.modules) fun acc r => if acc.contains r then acc else acc.push r
  for (extName, m) in moduleReads do
    let some i := env.getModuleIdx? m | continue
    unless s.hasEntries i do continue
    let some d := importedAt? i | out := { out with complete := false }; continue
    let digest := if ownTables.contains extName then unvouchedDigest else
      (d.extMods.find? (·.1 == extName)).map (·.2) |>.getD absentEntryDigest
    out := { out with readModules := out.readModules.push (extName, m, digest) }
  -- Index keys (LINUX-4034, Key 2 of LINUX-2693's finer keys).
  let indexed ← indexedExtensions
  let whole := reads.states.foldl (·.insert ·) ({} : NameHashSet)
  -- A read by key stands for a whole read only if no code outside the toolchain ran where it can see the keyed state and
  -- the recorder kept every query, and the extension is registered once (`indexedExtensions`); otherwise it is read
  -- whole. A simproc that is not builtin runs in `SimpM`, inside the simp call that ran it: it can see that call's keyed
  -- state, the simp family's (the simp sets and the simprocs, `TreeKind.key` `simp`), and reaches grind's theorems and
  -- the instance table only through a route that records its read (tests/elab/usageKeysRoutes.lean), so it makes the
  -- simp family whole and nothing else (LINUX-4034's architect, R1). A library's grind callback, or a builtin table
  -- written after the seal, runs where every keyed state is: it makes every one whole.
  let librarySimprocs ← reads.treeSimprocs.filterM fun n => return !(← isToolchainSimproc n)
  let librarySimproc := !librarySimprocs.isEmpty
  -- a simproc this module declares and ran is its own
  let moduleOf (n : Name) : Name := match env.getModuleIdxFor? n with
    | some i => env.header.moduleNames[i.toNat]?.getD env.mainModule
    | none => env.mainModule
  let named := (librarySimprocs.map fun n => (n, moduleOf n)).qsort fun a b => Name.cmp a.1 b.1 == .lt
  out := { out with librarySimprocs := named }
  let libraryCallback ← libraryObserver
  let keyedCause? (ix : IndexedExtension) : Option WholeCause :=
    if !reads.treeComplete then some .bound
    else if librarySimproc && ix.kind.key matches .simp then some .librarySimproc
    else if libraryCallback then some .libraryCallback
    else none
  -- Each indexed extension read whole, with why (`WholeCause`): a public getter, or a read by key that cannot stand.
  let mut treeWhole : Array (Name × WholeCause) := reads.states.filterMap fun e =>
    match indexed[e]? with
    | some (some _) => some (e, .publicGetter)
    | _ => none
  -- An extension whose readers by key also record the classes they looked up (`IndexedExtension.classReads`, the
  -- instance table) falls back to those reads, the base's record, where its reads by key cannot stand: it is neither
  -- keyed nor read whole.
  let (keyed₀, states₀, wholeKeyed) := reads.treeKeyed.foldl
    (init := ((#[] : Array IndexedExtension), reads.states, (#[] : Array (Name × WholeCause))))
    fun (ks, ss, ws) e =>
      if whole.contains e then (ks, ss, ws)
      else match indexed[e]? with
        | some (some ix) =>
          match keyedCause? ix with
          | none => (ks.push ix, ss, ws)
          | some c => if ix.classReads then (ks, ss, ws) else (ks, ss.push e, ws.push (e, c))
        | _ => (ks, ss.push e, ws.push (e, .notKeyed))
  treeWhole := treeWhole ++ wholeKeyed
  -- The recorded queries of each trie of each extension read by key, found by the trie's id (`Lean.usageTreeId`): a
  -- query of any other tree saw none of their entries.
  let byTree : Std.HashMap UInt64 (Array (Array UInt64)) := reads.treeQueries.foldl (init := {}) fun m q =>
    if h : 0 < q.size then m.alter q[0] fun o => some ((o.getD #[]).push q) else m
  let trieSet (ix : IndexedExtension) (trie : UInt64) : TreeQuerySet × Array UInt64 := Id.run do
    let mut s : TreeQuerySet := { ext := ix.name, trie }
    let mut returned : Array UInt64 := #[]
    for q in byTree.getD (usageTreeId (usageTreeTag ix.name) trie) #[] do
      let kind : UInt64 := q[1]?.getD 0xff
      if kind == 0 then s := { s with strict := s.strict.push (q.extract 2) }
      else if kind == 1 then s := { s with unify := s.unify.push (q.extract 2) }
      else if kind == 2 then
        if let some c := q[2]? then s := { s with buckets := s.buckets.push c }
      else if kind == 3 then
        if let some n := q[2]? then returned := returned.push n
    return ({ s with
      strict := s.strict.qsort treeQueryLt, unify := s.unify.qsort treeQueryLt
      buckets := s.buckets.qsort (· < ·) |>.eraseReps }, returned.qsort (· < ·) |>.eraseReps)
  let sets := keyed₀.flatMap fun ix => ix.tries.map fun t => (ix, t, trieSet ix t)
  let base : TreeQueries := {
    trees := (sets.map (·.2.2.1)).qsort fun a b => Name.quickLt a.ext b.ext || (a.ext == b.ext && a.trie < b.trie)
    symbols := reads.treeSymbols.qsort (· < ·) |>.eraseReps }
  -- The closure's entries of the extensions read by key, with their kinds.
  let entries : Array (IndexedExtension × TreeEntry) := imported.foldl (init := #[]) fun acc (_, d) =>
    keyed₀.foldl (init := acc) fun acc ix =>
      match d.extTrees.find? (·.ext == ix.name) with
      | some x => x.entries.foldl (init := acc) fun acc x => acc.push (ix, x)
      | none => acc
  -- The names asked about, those of every entry a query selects, and, to a fixpoint, those of every entry sharing one of
  -- them: so the selection holds every entry that can erase, unerase or relabel an entry the reader saw (a converse
  -- orientation, an equation list, a grind origin).
  let mut names : Std.HashSet UInt64 := reads.treeNames.foldl (·.insert ·) {}
  let mut byName : Std.HashMap UInt64 (Array Nat) := {}
  let idx0 := keyed₀.foldl (init := ({} : NameMap TreeQueryIndex)) fun m ix => m.insert ix.name (base.indexFor ix.name)
  for h : i in [0:entries.size] do
    let (ix, x) := entries[i]
    for n in x.names do
      byName := byName.alter n fun o => some ((o.getD #[]).push i)
    if treeSelectedByQueries ((idx0.find? ix.name).getD {}) ix.kind x then
      names := x.names.foldl (·.insert ·) names
  let mut todo := names.toArray
  while h : 0 < todo.size do
    let n := todo[todo.size - 1]
    todo := todo.pop
    for i in byName.getD n #[] do
      for m in (entries[i]!).2.names do
        unless names.contains m do
          names := names.insert m
          todo := todo.push m
  let queries := { base with names := names.toArray.qsort (· < ·) }
  -- The self-check (`treeUncovered`): an imported entry a retrieval returned that the rule does not select for the
  -- recorded queries makes its extension a whole read, and is listed.
  let mut uncovered : Array TreeUncovered := #[]
  for (ix, trie, (_, returned)) in sets do
    for m in treeUncovered (queries.indexFor ix.name) ix.name ix.kind trie imported returned do
      uncovered := uncovered.push { rule := ix.kind.key.name, module := m, ext := ix.name, trie }
  let (keyed, states) := keyed₀.foldl (init := ((#[] : Array IndexedExtension), states₀)) fun (ks, ss) ix =>
    if uncovered.any (·.ext == ix.name) then (ks, if ix.classReads then ss else ss.push ix.name) else (ks.push ix, ss)
  let stateRows := addKeyedRows imported (·.extMods) id <|
    (states ++ keyed.map (·.name)).foldl (fun rows k => rows.insert k #[]) {}
  for extName in states do
    out := { out with readStates := out.readStates.push (extName,
      if ownTables.contains extName then unvouchedDigest else readClosureDigest (stateRows.getD extName #[])) }
  treeWhole := treeWhole ++ (states.filter fun e => uncovered.any (·.ext == e)).map (·, WholeCause.selfCheckMiss)
  out := { out with
    uncovered := uncovered.qsort fun a b => Name.quickLt a.ext b.ext || (a.ext == b.ext &&
      (a.trie < b.trie || (a.trie == b.trie && Name.quickLt a.module b.module)))
    treeWhole := treeWhole.qsort fun a b => Name.quickLt a.1 b.1 }
  unless keyed.isEmpty do
    -- The toolchain's own entries of each extension read by key: those of the modules without usage digests, which
    -- `imported` leaves out, in the buckets the reader queried (`treeCoreFixed` reads no other). Read raw, so the writer
    -- records no read of them.
    let toolchainModules := env.header.moduleNames.zipIdx.filter fun (_, i) => !s.hasEntries i
    let coreOf (ix : IndexedExtension) (idx : TreeQueryIndex) : Array TreeEntry := Id.run do
      let some pext := exts.find? (·.name == ix.name) | return #[]
      let queried (tree b : UInt64) : Bool := match idx.tries[tree]? with
        | some t => t.strictByRoot.contains b || t.unifyByRoot.contains b
        | none => false
      return toolchainModules.foldl (init := #[]) fun acc (_, i) =>
        (pext.getModuleEntriesRaw env i).foldl (init := acc) fun acc x =>
          match ix.bucketOf x with
          | some (tree, b) =>
            if !queried tree b then acc else
            match ix.keys x with
            | some k => acc.push
              { bucket := k.bucket, path := k.path, names := k.names, tree := k.tree, digest := unvouchedDigest }
            | none => acc
          | none => acc
    let keptTrees := queries.trees.filter fun t => keyed.any (·.name == t.ext)
    out := { out with
      treeQueries := { queries with trees := keptTrees }
      readTrees := keyed.flatMap fun ix =>
        let idx := queries.indexFor ix.name
        let core := coreOf ix idx
        let wholeDigest := readClosureDigest (stateRows.getD ix.name #[])
        ix.tries.map fun trie =>
          let fixed := treeCoreFixed idx trie core
          { ext := ix.name, kind := ix.kind, trie, whole := wholeDigest
            selection := treeSelectionDigest idx ix.name ix.kind trie imported fixed, fixed } }
  let readScopes := reads.scopes
  let scopeRows := addKeyedRows imported (·.extScopes) (fun (e, n, d) => ((e, n), d)) <|
    readScopes.foldl (fun rows k => rows.insert k #[]) {}
  for (extName, ns) in readScopes do
    out := { out with readScopes := out.readScopes.push (extName, ns,
      readClosureDigest (scopeRows.getD (extName, ns) #[])) }
  let instRows := addKeyedRows imported (·.extInsts) id <| reads.instances.foldl (fun rows k => rows.insert k #[]) {}
  for cls in reads.instances do
    out := { out with readInstances := out.readInstances.push (cls,
      readClosureDigest (instRows.getD cls #[])) }
  for m in reads.headers do
    let some i := env.getModuleIdx? m | continue
    unless s.hasEntries i do continue
    let some ds := importedAt? i | out := { out with complete := false }; continue
    out := { out with readHeaders := out.readHeaders.push (m, ds.headerDigest) }
  return { out with
    complete := out.complete &&
      out.found.all (·.2.2 != unvouchedDigest) &&
      out.foundAll.all (· != unvouchedDigest) &&
      out.readDecls.all (·.2.2.2 != unvouchedDigest) &&
      out.readModules.all (·.2.2 != unvouchedDigest) &&
      out.readScopes.all (·.2.2 != unvouchedDigest) &&
      out.readStates.all (·.2 != unvouchedDigest) &&
      out.readInstances.all (·.2 != unvouchedDigest) &&
      out.readHeaders.all (·.2 != unvouchedDigest) &&
      out.readTrees.all (·.selection != unvouchedDigest)
    found := out.found.qsort twoNameDigestLt
    readDecls := out.readDecls.qsort threeNameDigestLt
    readModules := out.readModules.qsort twoNameDigestLt
    readScopes := out.readScopes.qsort twoNameDigestLt
    readStates := out.readStates.qsort nameDigestLt
    readInstances := out.readInstances.qsort nameDigestLt
    readHeaders := out.readHeaders.qsort nameDigestLt
    readTrees := out.readTrees.qsort fun a b => Name.quickLt a.ext b.ext || (a.ext == b.ext && a.trie < b.trie) }

private def twoNameDigestJsonInto (acc : String) (row : Name × Name × Digest) : String :=
  let (a, b, d) := row
  (digestJsonInto ((nameJsonInto ((nameJsonInto (acc.push '[') a).push ',') b).push ',') d).push ']'

private def threeNameDigestJsonInto (acc : String) (row : Name × Name × Name × Digest) : String :=
  let (a, b, c, d) := row
  let acc := (nameJsonInto ((nameJsonInto (acc.push '[') a).push ',') b).push ','
  (digestJsonInto ((nameJsonInto acc c).push ',') d).push ']'

/-- `acc` followed by the pair `[n, d]` as `Json.compress` prints it. -/
private def nameDigestJsonInto (acc : String) (nd : Name × Digest) : String :=
  (digestJsonInto ((nameJsonInto (acc.push '[') nd.1).push ',') nd.2).push ']'

/-- `acc` followed by `d` as `Json.compress` prints it, or by `null`. -/
private def optDigestJsonInto (acc : String) : Option Digest → String
  | some d => digestJsonInto acc d
  | none => acc ++ "null"

/-- The rows of `rows` in the order a `NameMap` built from them in order gives them back: sorted by `Name.quickCmp`,
each name once, with the digest of its last row. Lake reads such rows of a `.usage` into a `NameMap`. -/
private def nameMapRows (rows : Array (Name × Digest)) : Array (Name × Digest) :=
  let m : NameMap Digest := rows.foldl (fun m (n, d) => m.insert n d) {}
  m.foldl (init := Array.emptyWithCapacity m.size) fun a n d => a.push (n, d)

/-- Where `writeUsage` writes the module's part of its usage key (`writeUsekeyPart`, `lean --usekey`) and, with
`compact?` (`lean --usage-compact`), the compact record of its `.usage`, and what it reads of the compile besides the
usage data: the closure's artifacts as the setup gives them (`ModuleSetup.importArts`) and the `.olean` the compile
wrote. -/
structure UsekeyPartRequest where
  path : System.FilePath
  importArts : NameMap ImportArtifacts
  olean : System.FilePath
  compact? : Option System.FilePath := none
  /-- Where the importer views go (`lean --usekey-views`, `usekey.views`): `path` with `.views` added without it. -/
  views : System.FilePath := path.addExtension "views"

/-- The fields of one importer view of the `.usage` that differ between the private view and a `module` file's exported
one (`writeUsekeyPart`, Lake's `ImporterView`). -/
structure UsekeyPartView where
  ext : OwnReadDigests
  moduleDigest : Digest
  own : Array (Name × Digest)
  provides : Array Name × Array Name
  providesDigest : Digest
  specKeys : Array (Digest × Name)
  /-- The digest of the view's compiler-table record (`TableRecord.digest`). -/
  table : Digest
  /-- The parts of each own constant (LINUX-4034, the `.usage`'s `ownParts`), in `own`'s order; empty for a `module`
  file's exported view, as Lake's `ImporterView` has none there. -/
  ownParts : Array (Name × Digest) := #[]
  /-- The module's closure parts (LINUX-4034, the `.usage`'s `closureParts`): the private view's only. -/
  closureParts? : Option (Digest × Array Digest) := none

/-- A row of the `.usage`'s `closureFlat` as the part of the key takes it (`writeUsekeyPart`): the module, whether the
compile loaded it with data, with its IR, and with its private part (`importAll`), the digest of its header's imports
and its compiler-table digest as the compile computed them (`none` where it had none). -/
structure UsekeyPartRow where
  module : Name
  hasData : Bool
  hasIR : Bool
  importAll : Bool
  imports? : Option Digest
  table? : Option Digest

/-- What `writeUsekeyPart` takes of the `.usage` that `writeUsage` wrote, each field as the `.usage` holds it, and the
digest of the `.usage` bytes (`usage`). -/
structure UsekeyPartData where
  usage : Digest
  isModule : Bool
  /-- The modules the header imports, in its order. -/
  directImports : Array Name
  closure : Digest
  /-- Each row of the `.usage`'s `closureFlat`, in its order. -/
  flatRows : Array UsekeyPartRow
  digested : Array (Name × Digest)
  importedClosures : Array (Name × Digest)
  importedDigests : Array (Name × Digest)
  extra : Array Name
  imports : Digest
  indirect : Array Name
  sealedReads : Array Name
  sealedReadsComplete : Bool
  /-- `writeUsage`'s `recorderHeapFailure`: the error number of the recorder heap's failed reservation, 0 when the heap
  had its arena. -/
  recorderHeapFailure : UInt32
  /-- The private view. -/
  privateView : UsekeyPartView
  /-- A `module` file's exported view, if the `.usage` has an `exported` object. -/
  exported? : Option UsekeyPartView
  noskip : Bool
  used : Array (Name × Array (Name × Digest))
  specLookups : Array (Digest × Digest)

/-- The version of the `usekey.part` layout (`writeUsekeyPart`, `doc/dev/usekey-part.md`). -/
def usekeyPartVersion : Nat := 6

/-- An importer view of the `.usage` (the `.usekey`'s `importer` or `importerE`): the bytes Lake's
`ImporterView.importerJson` gives, compressed, for view `v` of the `.usage` that `d` describes, with `importedClosures`
(empty for the exported view). Lake reads `own` and `importedClosures` into a `NameMap` (`nameMapRows`); the other
fields keep the `.usage`'s order. -/
private def importerViewJsonOf (d : UsekeyPartData) (v : UsekeyPartView) (importedClosures : Array (Name × Digest)) :
    String := Id.run do
  let mut out := digestJsonInto "{\"closure\":" d.closure
  if let some (o, ts) := v.closureParts? then
    out := (arrayJsonInto ((digestJsonInto (out ++ ",\"closureParts\":[") o).push ',') ts digestJsonInto).push ']'
  out := arrayJsonInto (out ++ ",\"extDecls\":") v.ext.extDecls twoNameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"extInsts\":") v.ext.extInsts nameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"extMods\":") v.ext.extMods nameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"extScopes\":") v.ext.extScopes twoNameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"extTrees\":") v.ext.extTrees treeExportJsonInto
  out := digestJsonInto (out ++ ",\"headerDigest\":") v.ext.headerDigest
  out := arrayJsonInto (out ++ ",\"importedClosures\":") (nameMapRows importedClosures) nameDigestJsonInto
  out := digestJsonInto (out ++ ",\"imports\":") d.imports
  out := arrayJsonInto (out ++ ",\"indirect\":") d.indirect nameJsonInto
  out := digestJsonInto (out ++ ",\"moduleDigest\":") v.moduleDigest
  out := arrayJsonInto (out ++ ",\"own\":") (nameMapRows v.own) nameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"ownParts\":") (nameMapRows v.ownParts) nameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"ownTheorems\":") v.ext.ownTheorems nameDigestJsonInto
  out := arrayJsonInto ((arrayJsonInto (out ++ ",\"provides\":[") v.provides.1 nameJsonInto).push ',') v.provides.2
    nameJsonInto |>.push ']'
  out := digestJsonInto (out ++ ",\"providesDigest\":") v.providesDigest
  -- only for a compile whose recorder heap was not reserved, as Lake's view writes it
  if d.recorderHeapFailure != 0 then
    out := out ++ s!",\"recorderHeapFailure\":\"recorder heap not reserved: {d.recorderHeapFailure}\""
  out := arrayJsonInto (out ++ ",\"sealedReads\":") d.sealedReads nameJsonInto
  out := out ++ ",\"sealedReadsComplete\":" ++ toString d.sealedReadsComplete
  out := arrayJsonInto (out ++ ",\"specKeys\":") v.specKeys fun acc (k, n) =>
    (nameJsonInto ((digestJsonInto (acc.push '[') k).push ',') n).push ']'
  out := digestJsonInto (out ++ ",\"table\":") v.table
  return out.push '}'

/-- Whether `arts` are a `module` file's (Lake's `ImportArtifacts.isModuleSystem`: an IR row besides the `.olean` row). -/
private def isModuleSystemArts (arts : ImportArtifacts) : Bool :=
  arts.toArrays.size > 1

/--
The closure rows as the part's header holds them (`doc/dev/usekey-part.md`, format 5): one hex digit of flags per
module of `importArts`, in its order (`1` a row names it, `2` with data, `4` `importAll`, `8` with IR; the last row's
for a module with several), whether each row names a module of `importArts` and no module has two (`rowsExact`), and
`rowsDigest` of the rows with data and of those of them that are `module` files. Lake derives the key's pins from the
digits and checks the rows against its bindings by the digests.
-/
private def usekeyRows (rows : Array UsekeyPartRow) (importArts : NameMap ImportArtifacts) :
    String × Bool × Digest × Digest := Id.run do
  let byName : NameMap UsekeyPartRow := rows.foldl (init := {}) fun rs r => rs.insert r.module r
  let exact := byName.size == rows.size && rows.all fun r => importArts.contains r.module
  let mut digits := ""
  let mut data : Array UsekeyPartRow := #[]
  let mut dataModules : Array UsekeyPartRow := #[]
  for (m, arts) in importArts do
    match byName.find? m with
    | none => digits := digits.push '0'
    | some r =>
      let flags := 1 + (if r.hasData then 2 else 0) + (if r.importAll then 4 else 0) + (if r.hasIR then 8 else 0)
      digits := digits.push (Nat.digitChar flags)
      if r.hasData then
        data := data.push r
        if isModuleSystemArts arts then dataModules := dataModules.push r
  return (digits, exact, rowsDigest data, rowsDigest dataModules)
where
  rowsDigest (rs : Array UsekeyPartRow) : Digest :=
    ({} : Enc).array rs (fun e r => e.name r.module |>.opt r.imports? Enc.digest |>.opt r.table? Enc.digest) |>.finish

/--
Writes the module's part of its usage key to `req.path` (`lean --usekey`; the layout is `doc/dev/usekey-part.md`,
format 6): a header line of JSON; the private importer view of the `.usage` (`importerViewJsonOf`) and, for a `module`
file with an exported view, that one go to `req.views` (`lean --usekey-views`), which the header names by its digest,
with each view's head (the four digests a version-28 key keeps of it). The header holds what Lake checks or copies
into its version-28 key: the
closure rows as flags per module of `req.importArts` with the digests of the rows with data (`usekeyRows`), from which
Lake derives the key's pins and checks the rows against its own bindings, the `extra` modules with the `moduleDigest` of
each as the compile imported it, the closure strategy (`flat`, Lake's `flatClosure`), the direct imports' closures, the
`fileDigest` and `Digest.ofBytes` of `req.olean`, for a `module` file the `fileDigest` of its `.olean.server` and
`.olean.private`, the digest of the `.usage` bytes, and `refused`: `"uncovered"`, with the views empty, when a module of
`req.importArts` that the compile loaded with data carried no digests (Lake's `UsageSidecar.uncoveredModule?`), which
`uncovered` names. The part reads no import's artifacts: the compile's read record (`lean --reads`) would hold such a
read, which the key does not determine with the usage cutoff on. Lake joins the part with what only it has, or has
hashed already (its trace hashes, the compile's log, the closure of the imports' current keys, the pins and the hash of
the pinned files, `pinsHash`, and of each `extra` module's `.olean`), into the `.usekey`. With `req.compact?`, it first
writes there the compact record of the `.usage` that the usage index keeps (`PrefilterUsage.encode`,
`lean --usage-compact`): empty with `refused`, or when the record cannot encode a name, and written either way, since a
service action's declared outputs must exist.
-/
def writeUsekeyPart (req : UsekeyPartRequest) (d : UsekeyPartData) : IO Unit := do
  let importArts := req.importArts
  let flat := if d.isModule then importArts.any fun _ arts => isModuleSystemArts arts
    else d.directImports.any fun m => (importArts.find? m).any isModuleSystemArts
  -- the modules the compile loaded with data, for a closure checked row by row that has rows
  let loaded? : Option NameSet := if flat && !d.flatRows.isEmpty then
      some (d.flatRows.foldl (init := {}) fun s r => if r.hasData then s.insert r.module else s)
    else none
  let digested := d.digested.map (·.1)
  let uncovered := importArts.foldl (init := (none : Option Name)) fun found? m _ =>
    if found?.isSome then found?
    else if loaded?.any (!·.contains m) then none
    else if (digested.binSearch m Name.quickLt).isSome then none
    else some m
  let covered := uncovered.isNone
  let importedDigests : NameMap Digest := d.importedDigests.foldl (fun m (n, x) => m.insert n x) {}
  let extra := d.extra.map fun m => (m, importedDigests.find? m)
  let (rows, rowsExact, rowsData, rowsDataModules) := usekeyRows d.flatRows importArts
  -- the planted defect of `writeUsage` (`LEAN_USAGE_ROWS_PLANT=part`): the part's digests of the rows changed
  let plant := (← IO.getEnv "LEAN_USAGE_ROWS_PLANT") == some "part"
  let (rowsData, rowsDataModules) := if plant then (⟨rowsData.hi ^^^ 1, rowsData.lo⟩,
    ⟨rowsDataModules.hi ^^^ 1, rowsDataModules.lo⟩) else (rowsData, rowsDataModules)
  let oleanBytes ← IO.FS.readBinFile req.olean
  let parts? ← if d.isModule then do
      let server ← fileDigest (req.olean.addExtension "server")
      let priv ← fileDigest (req.olean.addExtension "private")
      pure (some (server, priv))
    else pure none
  let (importer, importerE?, compact) :=
    if covered then
      let p : PrefilterUsage :=
        { noskip := d.noskip, digested, used := d.used, extra := d.extra, specLookups := d.specLookups }
      let compact := (PrefilterUsage.encode p d.usage).getD .empty
      ((importerViewJsonOf d d.privateView d.importedClosures).toUTF8,
        d.exported?.map (fun v => (importerViewJsonOf d v #[]).toUTF8), compact)
    else (ByteArray.empty, none, ByteArray.empty)
  -- The part, the views and the compact record are written in place, not through a temporary file and a rename
  -- (`writeFileReplacing`): their names are the action's declared outputs, whose create the read record holds as the
  -- compile's own (scratch), and locally they are in the compile's stage directory, which no other build reads
  if let some path := req.compact? then
    IO.FS.writeBinFile path compact
  let views := importer ++ importerE?.getD .empty
  IO.FS.writeBinFile req.views views
  -- A view's head: the four digests a key keeps of it (`.usekey` version 28)
  let head (v : UsekeyPartView) : String :=
    let h := digestJsonInto (digestJsonInto "{\"closure\":" d.closure ++ ",\"imports\":") d.imports
    let h := digestJsonInto (digestJsonInto (h ++ ",\"moduleDigest\":") v.moduleDigest ++ ",\"table\":") v.table
    h.push '}'
  let mut h := "{"
  h := arrayJsonInto (h ++ "\"extra\":") extra fun acc (m, x) =>
    (optDigestJsonInto ((nameJsonInto (acc.push '[') m).push ',') x).push ']'
  h := h ++ ",\"flat\":" ++ toString flat
  h := arrayJsonInto (h ++ ",\"importedClosures\":") d.importedClosures nameDigestJsonInto
  h := h ++ ",\"importer\":" ++ toString importer.size
  h := h ++ ",\"importerE\":" ++ (importerE?.elim "null" (toString ·.size))
  h := h ++ ",\"importerEHead\":" ++ (if importerE?.isSome then d.exported?.elim "null" head else "null")
  h := h ++ ",\"importerHead\":" ++ head d.privateView
  h := digestJsonInto (h ++ ",\"olean\":") (fileDigestOfBytes oleanBytes)
  h := digestJsonInto (h ++ ",\"oleanSha\":") (Digest.ofBytes oleanBytes)
  h := optDigestJsonInto (h ++ ",\"private\":") (parts?.map (·.2))
  h := h ++ ",\"refused\":" ++ (if covered then "null" else "\"uncovered\"")
  h := ((h ++ ",\"rows\":\"") ++ rows).push '"'
  h := digestJsonInto (h ++ ",\"rowsData\":") rowsData
  h := digestJsonInto (h ++ ",\"rowsDataModules\":") rowsDataModules
  h := h ++ ",\"rowsExact\":" ++ toString rowsExact
  h := optDigestJsonInto (h ++ ",\"server\":") (parts?.map (·.1))
  h := h ++ ",\"uncovered\":" ++ (uncovered.elim "null" (nameJsonInto ""))
  h := digestJsonInto (h ++ ",\"usage\":") d.usage
  h := h ++ ",\"version\":" ++ toString usekeyPartVersion
  h := (digestJsonInto (h ++ ",\"views\":") (Digest.ofBytes views)).push '}'
  IO.FS.writeBinFile req.path (h.toUTF8.push 10)

/-- The version of the `.bodyreads` layout (`writeUsage`). -/
def bodyReadsVersion : Nat := 1

@[extern "lean_usage_body_reads"]
private opaque kernelBodyReadsNative : BaseIO (Array Name)

/-- The constants whose value the kernel unfolded while this process recorded reads, in no particular order: the
recorder `lean_usage_note_body_read` in `src/library/usage_digest.cpp`, which `type_checker::unfold_definition_core`
calls for every delta unfold, for definitions and theorems alike, in every kernel check and every kernel call made
during elaboration. None in stage0, whose kernel has no such hook. -/
private def kernelBodyReads : BaseIO (Array Name) :=
  if Internal.isStage0 () then pure #[] else kernelBodyReadsNative

/-- Per imported module, sorted: each constant of `names` with its digest in that module, under the resolver's module
and, when `Environment.getKernelDeclarersIfOther?` lists declarers, under each of them, as `moduleUsed` lists a node.
A local constant is left out, and so is a constant without a digest in a module (its `.olean` carries none). -/
private def bodyReadDigests (env : Environment) (names : Array Name) : Array (Name × Array (Name × Digest)) :=
  let s := state env
  let push (m : Array (Array (Name × Digest))) (i : ModuleIdx) (c : Name) :=
    match s.findAt? i c with
    | some d => m.modify i.toNat (·.push (c, d))
    | none => m
  let byMod := names.foldl (init := Array.replicate env.header.modules.size #[]) fun m c =>
    let r? := env.getModuleIdxFor? c
    let m := r?.elim m (push m · c)
    (env.getKernelDeclarersIfOther? c r?).elim m (·.foldl (fun m k => if r? == some k then m else push m k c) m)
  byMod.zipIdx.filterMap (fun (v, i) =>
      if v.isEmpty then none else some (env.header.modules[i]!.module, v.qsort fun a b => Name.quickLt a.1 b.1))
    |>.qsort fun a b => Name.quickLt a.1 b.1
/-- The reads of the `module` files that the current `module` file loaded with their private part (`import all`),
again against their exported digests (E): the exported digest of each used node and by-name read that has one, and the
exported rows of each declaration-keyed, module and header read. Such a reader still sees those modules' exported view
in its public scope, and an unchanged private digest does not vouch for an unchanged exported one. -/
private structure ExportedReads where
  used : Array (Name × Array (Name × Digest)) := #[]
  found : Array (Name × Name × Digest) := #[]
  readDecls : Array (Name × Name × Name × Digest) := #[]
  readModules : Array (Name × Name × Digest) := #[]
  readHeaders : Array (Name × Digest) := #[]
  /-- Each such module with the provides digest of its exported view, sorted by name (`digestedE`). -/
  digested : Array (Name × Digest) := #[]
  /-- Whether the current module read every imported declaration (`foundAll`), whose digest folds the private view of
  such a module while its public scope saw the exported one: the module then is never skipped. A read of an
  extension's state over the closure (`readStates`, `readScopes`, `readInstances`) needs no exported row: a module
  loaded with its private part gives its importer that part's entries alone. -/
  closureRead : Bool := false

private def exportedReads (env : Environment) (usedMods : Array (Name × Array (Name × Digest)))
    (reads : ReadDigests) : ExportedReads := Id.run do
  unless env.header.isModule do return {}
  let moduleData := env.header.moduleDataSealed.get
  let dual : NameMap ModuleIdx := env.header.moduleNames.zipIdx.foldl (init := {}) fun m (n, i) =>
    if moduleData[i]?.any (·.isModule) && env.header.modules[i]?.any (·.importAll) then m.insert n i else m
  if dual.isEmpty then return {}
  let es := (extE.getStateRaw (asyncMode := .mainOnly) env).importedModuleEntries
  let tableOf (i : ModuleIdx) := es[i.toNat]?.getD #[]
  let rdOf (i : ModuleIdx) : Option OwnReadDigests := (extDigestsExtE.getModuleEntriesRaw env i)[0]?
  let used := usedMods.filterMap fun (m, cs) => do
    let i ← dual.find? m
    let ds := cs.filterMap fun (n, _) => (n, ·) <$> findIn? (tableOf i) n
    if ds.isEmpty then none else some (m, ds)
  -- A name absent from the exported view is an observation of it too (a lookup in the public scope that misses).
  let found := reads.found.filterMap fun (m, n, _) => do
    let i ← dual.find? m
    let some d := findIn? (tableOf i) n | return (m, n, absentEntryDigest)
    let exact := (rdOf i).bind fun ds => (ds.ownTheorems.binSearch (n, default) nameDigestLt).map (·.2)
    return (m, n, kernelReadDigest d exact)
  let readDecls := reads.readDecls.filterMap fun (e, m, n, _) => do
    let i ← dual.find? m
    let d := (rdOf i).bind fun ds => (ds.extDecls.binSearch (e, n, ⟨0, 0⟩) twoNameDigestLt).map (·.2.2)
    return (e, m, n, d.getD absentEntryDigest)
  let readModules := reads.readModules.filterMap fun (e, m, _) => do
    let i ← dual.find? m
    return (e, m, ((rdOf i).bind fun ds => (ds.extMods.find? (·.1 == e)).map (·.2)).getD absentEntryDigest)
  let readHeaders := reads.readHeaders.filterMap fun (m, _) => do
    let i ← dual.find? m
    return (m, ((rdOf i).map (·.headerDigest)).getD absentEntryDigest)
  -- Each such module's exported names (the provides digest of its exported view, `Markers.provides`): a presence
  -- query in the public scope (`contains`) depends on them, and the resolver records it against the private names
  -- (`resolvedGroups`) only.
  let digested := dual.toList.toArray.filterMap fun (m, i) => do
    return (m, (← Markers.ofPayload? (tableOf i)).provides)
  let closureRead := reads.foundAll.isSome
  return { used, found, readDecls, readModules, readHeaders, closureRead,
           digested := digested.qsort (Name.quickLt ·.1 ·.1) }

/-- A digest of a module's header: whether it is a `module` file (`ModuleData.isModule`, `ModuleHeader.isModule`) and
its imports as the header lists them, each with its flags. Lake compares the one the compile recorded for each module of
its closure (`closureFlat`) with the module's current header; the kind is in it because it decides how the module loads,
and whether a `module` importer may import it at all (`importModulesCore`). -/
def importsDigest (isModule : Bool) (imports : Array Import) : Digest :=
  (({} : Enc).bool isModule |>.array imports fun e imp =>
    e.name imp.module |>.bool imp.importAll |>.bool imp.isExported |>.bool imp.isMeta).finish

/-- The code of `IRPhases` in `closureFlat`. -/
def irPhasesCode : IRPhases → Nat
  | .runtime => 0 | .comptime => 1 | .all => 2

/-- The JSON of a `TableRecord`: `{"digest": D, "digests": [[name, D or null], ...]}`. -/
private def tableRecordJsonInto (acc : String) (r : TableRecord) : String :=
  let acc := digestJsonInto (acc ++ "{\"digest\":") r.digest
  (arrayJsonInto (acc ++ ",\"digests\":") r.digests fun acc (n, d?) =>
    let acc := (nameJsonInto (acc.push '[') n).push ','
    (d?.elim (acc ++ "null") (digestJsonInto acc)).push ']').push '}'

/-- Whether a value of type `t` holds raw extension states: `t` is `EnvExtensionState` itself or a container of them
(`Array`, `List`, `Option`, `Task`, `Thunk`, nested), seen through type aliases (a definition at `t`'s head is unfolded,
at most `fuel` times). An extension handle (`EnvExtension EnvExtensionState`) holds none. -/
private partial def holdsStates (env : Environment) (t : Expr) (fuel : Nat := 32) : Bool :=
  let t := t.consumeMData
  let unfold (_ : Unit) : Bool :=
    match fuel, t.getAppFn with
    | k + 1, .const n us =>
      match env.find? n with
      | some (.defnInfo d) => holdsStates env ((d.value.instantiateLevelParams d.levelParams us).beta t.getAppArgs) k
      | _ => false
    | _, _ => false
  match t.getAppFn, t.getAppNumArgs with
  | .const n _, 0 => n == ``EnvExtensionState || unfold ()
  | .const n _, 1 => ([``Array, ``List, ``Option, ``Task, ``Thunk].contains n && holdsStates env t.appArg! fuel) ||
    unfold ()
  | .const _ _, _ => unfold ()
  | _, _ => false

/-- Whether some field of the binder telescope `t` (its binders after the first `numParams`), or with `field? := some i`
field `i`, holds raw extension states (`holdsStates`). -/
private def rawStateField (env : Environment) (numParams : Nat) (field? : Option Nat) : Expr → Nat → Bool
  | .forallE _ d b _, k =>
    (k ≥ numParams && field?.all (· + numParams == k) && holdsStates env d) ||
      rawStateField env numParams field? b (k + 1)
  | _, _ => false

/-- Whether the inductive `s` holds raw extension states: a field of its single constructor does (`holdsStates`; with
`field? := some i`, field `i` does). The toolchain's are `Kernel.Environment`, `Environment`, `AsyncConst` and
`Environment.ConstPromiseVal` (the census prints them). -/
def holdsRawStates (env : Environment) (s : Name) (field? : Option Nat := none) : Bool := Id.run do
  let some (.inductInfo i) := env.find? s | return false
  let [c] := i.ctors | return false
  let some ci := env.find? c | return false
  return rawStateField env i.numParams field? ci.type 0

/-- The suffixes of the eliminators and no-confusion principles a structure's declaration generates. -/
private def eliminatorSuffixes : List String :=
  ["rec", "recOn", "casesOn", "brecOn", "below", "binductionOn", "ibelow", "noConfusion", "noConfusionType"]

/-- Whether `c` is an eliminator or no-confusion principle of a structure that holds raw extension states, or the
no-confusion principle of its constructor (`S.mk.noConfusion`). -/
private def isRawStateEliminator (env : Environment) (c : Name) : Bool :=
  match c with
  | .str p e => eliminatorSuffixes.contains e &&
    holdsRawStates env (match env.find? p with | some (.ctorInfo k) => k.induct | _ => p)
  | _ => false

/--
Whether naming `c` takes apart a structure that holds raw extension states (`holdsRawStates`), and so extracts its
fields, the raw-state ones included, with no record (LINUX-2693): `c` is one of the structure's eliminators or no-confusion
principles (`rec`, `recOn`, `casesOn`, `brecOn`, `below`, `binductionOn`, `ibelow`, `noConfusion`, `noConfusionType`),
or a matcher (`match_<n>`, the compiled form of `match` and of anonymous-constructor patterns) whose value applies one.
The fields' projection functions are members of S (`Lean.sealedDataReaders`), and a raw projection is
`projectsRawState`: with these, every form in which Lean extracts such a field.
-/
def takesApartConst (env : Environment) (c : Name) : Bool :=
  isRawStateEliminator env c ||
  match c with
  | .str _ e => e.startsWith "match_" &&
    ((env.find? c).bind (·.value? (allowOpaque := true))).any (·.getUsedConstants.any (isRawStateEliminator env))
  | _ => false

/-- The structure whose raw-state field `v` projects with a raw projection (`Expr.proj s i`, field `i` holding raw
extension states), if any. -/
def projectsRawState (env : Environment) (v : Expr) : Option Name :=
  match v.find? fun e => match e with | .proj s i _ => holdsRawStates env s (some i) | _ => false with
  | some (.proj s _ _) => some s
  | _ => none

/--
The members of `Lean.sealedDataReaders` that the test-only switch `LEAN_USAGE_SEALED_DROP_TEST` leaves out of S, for
the seal's plants (`usageCutoffSealedReader`'s `CASE@drop-GROUPS`): a comma-separated list of groups, `getStateImpl`
(`EnvExtension.getStateImpl`), `stateArrays` (the private projections whose value is an array of raw extension
states) and `takeApart` (the other forms of that extraction, `takesApartConst` and `projectsRawState`, as the name
`takeApart`). Unset in every build but those plants; it enters no key (Lake passes it on as it is, `Lake.usageTestEnv`).
-/
def sealedDropTest : IO NameSet := do
  let some v ← IO.getEnv "LEAN_USAGE_SEALED_DROP_TEST" | return {}
  let groups := v.splitOn ","
  let getStateImpl := [(`Lean.Environment, `Lean.EnvExtension.getStateImpl)]
  let stateArrays := [(`Lean.Environment, `Lean.Kernel.Environment.extensions),
    (`Lean.Environment, `Lean.Kernel.Environment.irBaseExts), (`Lean.Environment, `Lean.Environment.serverBaseExts),
    (`Lean.Environment, `Lean.Environment.serverBaseExts._default), (`Lean.Environment, `Lean.AsyncConst.exts?),
    (`Lean.Environment, `Lean.Environment.ConstPromiseVal.exts)]
  let dropped := (if groups.contains "getStateImpl" then getStateImpl else []) ++
    (if groups.contains "stateArrays" then stateArrays else [])
  let s := dropped.foldl (fun s (m, u) => s.insert (mkPrivateNameCore m u)) {}
  return if groups.contains "takeApart" then s.insert `takeApart else s

/-- The members of `Lean.sealedDataReaders` that the compile named, taken from the raw sets before any name is left out
for want of a digest: `used` (the constants of its terms, and the declarations its IR interpreter ran, `usedNames`) and
its nodes' references (their values, types and `implemented_by` targets); as `takeApart.<c>`, each constant of those
sets that takes apart a structure holding raw extension states (`takesApartConst`), and as `takeApart.proj.<structure>`,
each such structure whose raw-state field the code of one of its own declarations projects (`projectsRawState`); and, as
`extern.<symbol>`, each symbol of `Lean.sealedDataSymbols` that one of its own `@[extern]` declarations binds, or that
an inline extern pattern of one contains. Sorted. A reader the compile only found by name (its by-name reads, `found`)
is no sealed read: finding it reads its declaration, not import data, and every path that runs a declaration found by
name puts it in `used` (the interpreter records each declaration it resolves, `evalConst`'s included, `recordUsedName`;
LINUX-2693 ruling c554ea81). A compile that names none of them reads no import data past the seal except through code
outside its terms (FFI, `unsafeCast`). The writer writes it with `sealedReadsComplete`, false when the raw sets may miss
reads (an `--incr-load` run, or recording off). `drop` is `sealedDropTest`'s. -/
def sealedReadsOf (env : Environment) (nodes : Array Node) (used : NameSet) (drop : NameSet := {}) : Array Name :=
  let readers : Std.HashSet Name := sealedDataReaders.foldl (init := {}) fun s (m, u) =>
    let n := mkPrivateNameCore m u
    if drop.contains n then s else s.insert n
  let takeApart := !drop.contains `takeApart
  let hit (acc : Std.HashSet Name) (n : Name) : Std.HashSet Name :=
    if readers.contains n then acc.insert n
    else if takeApart && takesApartConst env n then acc.insert (`takeApart ++ n)
    else acc
  let acc := nodes.foldl (fun acc nd => nd.refs.foldl hit acc) (used.foldl hit {})
  let acc := if !takeApart then acc else nodes.foldl (init := acc) fun acc nd =>
    let v? := match env.find? nd.name with
      | some (.defnInfo d) => some d.value
      | some (.opaqueInfo o) => some o.value
      | _ => none
    match v?.bind (projectsRawState env) with
    | some s => acc.insert (`takeApart.proj ++ s)
    | none => acc
  let acc := nodes.foldl (init := acc) fun acc nd =>
    match getExternAttrData? env nd.name with
    | some d => d.entries.foldl (init := acc) fun acc e => match e with
      | .standard _ f => if sealedDataSymbols.contains f then acc.insert (Name.mkStr `extern f) else acc
      | .inline _ pat =>
        match sealedDataSymbols.find? fun s => (pat.splitOn s).length > 1 with
        | some s => acc.insert (Name.mkStr `extern s)
        | none => acc
      | _ => acc
    | none => acc
  acc.toArray.qsort Name.quickLt

/-- `own` is `localDigestsOf env nodes`, `provides` the module's `ownProvides` and `indirect` its `ownIndirect`, as
`setLocalDigests` stored them; `used` holds the imported names recorded while elaborating (`moduleUsed`'s `extra`), to
which the written `used` section adds each name the module's `TableRecord` asked about, since its `.olean` holds their
digests;
`lookups` the specialization-cache keys looked up (`lookedUpSpecKeys`). The extra module uses are the environment's
and `extraModUsesByChecks` (those of commands whose environment was discarded); if a compile ran code or read state
the used names do not cover (`compilerCodeSeen`, or a unification hint from an imported module with digests matched
inside a compile, `compileHints`), every imported module with digests is one. `closure` is the module's
`closureDigest`, which the writer computes here from the imported `.olean` files and the module's own `TableRecord`,
so that it stays out of the `.olean`. `importedClosures` records each direct import's closure digest as this compile
computes it from the `.olean` files it imported (`importClosures`), and `importedDigests` each extra module's
`moduleDigest` as it imported it: Lake writes a `.usekey` only if those are still what the modules' `.usekey` files say
when it writes it, so the key describes what the compile read. `digested` records each imported module's provides
digest, and
the `.resolved` sidecar written next to `path` (`path` with the extension `resolved`, `encodeResolved`) the module and
kinds every name of `used`, of the nodes' references and of `resolvedNames` resolves to (`resolvedGroups`), so that
Lake rebuilds the module when a closure module whose provides changed gains, loses or changes the kinds of any of those
names, or gives one of them a non-local attribute (`indirect`, which makes a fresh compile record that module as an
extra use); the `.usage` records the digest of its bytes (`resolvedDigest`, `Digest.ofBytes`). `resolvedAll` is set
when the whole resolver map was read (`allResolved`), so that Lake rebuilds the module when any closure module's
provides changed. Call it after every other output, including module serialization, which can run user exporters
and force deferred values. Its first action takes the snapshot of the recorded reads (`ReadSnapshot`), so that no read
of its own bookkeeping reaches the usage data; `resolvedNames` and `allResolved` it reads after that bookkeeping, as
`.resolved` must keep the writer's own lookups (see below).
Recording starts before the imports load (`Elab.processHeaderCore`): what import-time hooks read counts as read.
Selected entries containing references set `noskip`; merely exporting an unread reference does not.
Ordered imported headers have separate provider digests and `readHeaders` observations; ordinary
constant folds do not acquire those observations.
A `found` row of a name already in `used`, or of one their kernel references reach within `usage.referenceWalkBudget`
visited subterms (`reachedByRefs`), holds only the name's exact row (`exactReadDigest` of its `ownTheorems` entry), or
is left out when it has none: a change of its semantic digest changes a `used` digest, preserving the existing recheck
decision. A name the walk has not reached by then keeps its whole row: for a theorem, semantic own combined with the
exact kernel data in `ownTheorems`, including proof binders and metadata. `foundAll` likewise includes that exact
table without changing moduleDigest. The remaining
K1-K8 fields compare declaration entries, module entries, namespaces, whole states and instance
classes read. `readTrees` and `treeQueries` record each indexed extension read by key (simp sets, simprocs) by the
queries made of it (`TreeQueries`), and `extTrees` the module's own entries of them with their keys (LINUX-2693 Key 2).
`noskip` is also set when metadata is unavailable, and for every run that loaded an
`--incr-load` snapshot (`incrLoaded`), even one that reused no command: this process cannot
reconstruct the reads of reused commands, and `incrLoaded` does not say whether it reused any. It is also set when a
heartbeat limit was exceeded in this process (`Core.heartbeatExhausted`), even where the exception was caught and the
compile succeeded: heartbeats count allocations, so a compile of the same inputs need not reach the limit at the same
point, and what was elaborated after a caught exhaustion is not a function of the reads recorded.

The `.bodyreads` sidecar written next to `path` (`path` with the extension `bodyreads`, before the `.usage`, which is the
last output) lists, per imported module, each imported constant whose value the kernel unfolded during this compile
(`kernelBodyReads`), with its digest in that module (`bodyReadDigests`): the JSON object
`{"bodyReads":[[module,[[constant,digest],...]],...],"complete":bool,"version":n}`, keys in sorted order, no
whitespace, modules and each module's constants sorted by `Name.quickLt`, names as `nameToJson` writes them and
digests as `toJson` does. `complete` is false when the list cannot be relied on: in stage0 or with imported-read
recording off (`usageReadsEnabled`), or after an `--incr-load` snapshot, whose reused commands' kernel checks did not
run here; a reader must then treat every body as read. The digest is the one `own` records for the constant in its
module's `.usage`, which today covers its value. Lake reads nothing of it yet: it is the record for the
definition-body rule (LINUX-2693, step 6b), whose own digests will cover statements alone.

`recorderHeapFailure` is the error number of the recorder heap's failed reservation (`Lean.usageHeapFailure`), 0 when
the heap had its arena. When it is not 0, the frontend recorded no reads (unless the test-only fallback
`LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST=1` ran the recorders in the compile's arenas), the record is `noskip`, and its
`recorderHeapFailure` field is the string `"recorder heap not reserved: <errno>"` instead of `null`.

`serverImports` is whether the header loaded the imports in the language server's mode (`Elab.inServer` in the options
the header was processed with, `Elab.processHeaderCore`), which loads the server level of `module` imports: no digests
describe it, so the record is `noskip`. `opts` are the module's final options, which a top-level `set_option` of the
file changes after the imports loaded. -/
@[noinline]
def writeUsage (env : Environment) (nodes : Array Node) (own : Array (Name × Digest))
    (provides : Array Name × Array Name) (indirect : Array Name) (used : NameSet) (lookups : Array Expr)
    (incrLoaded : Bool) (path : System.FilePath) (opts : Options) (serverImports : Bool) (workspace : NameSet := {})
    (recorderHeapFailure : UInt32 := 0) (part? : Option UsekeyPartRequest := none) : IO Unit := do
  -- Before any bookkeeping: none of the writer's own reads may reach the usage data.
  let snapshot ← ReadSnapshot.take
  let bodyReads ← kernelBodyReads
  let byChecks ← extraModUsesByChecks
  let extraKinds ← extraModUseKinds
  let hints ← compileHints
  let compilerCode ← compilerCodeSeen
  let s := state env
  let allExtra := (getLocalExtraModUses env).foldl (·.insert ·) byChecks
  let importedHint := hints.any fun n =>
    let r? := env.getModuleIdxFor? n
    r?.any s.hasEntries || (env.getKernelDeclarersIfOther? n r?).any (·.any s.hasEntries)
  let allExtra := if compilerCode || importedHint then
      env.header.moduleNames.foldl (·.insert { module := ·, isExported := false, isMeta := false }) allExtra
    else allExtra
  let extraMods := allExtra.toArray.filter (fun u => (env.getModuleIdx? u.module).any s.hasEntries)
    |>.qsort fun a b => let k (u : ExtraModUse) := 2 * u.isExported.toNat + u.isMeta.toNat
      Name.quickLt a.module b.module || (a.module == b.module && k a < k b)
  let imported (ms : Array Name) (digest? : ModuleIdx → Option Digest) : Array (Name × Digest) :=
    (ms.qsort Name.quickLt).eraseReps.filterMap fun m => do
      return (m, ← digest? (← env.getModuleIdx? m))
  -- the module's own table records, as `setLocalDigests` stored them, whose private digest the closure digest takes
  let (record, recordE?) := match tableExt.getStateRaw env with
    | some rs => rs
    | none => (TableRecord.ofExports env own provides.1 (s.digestOf env), none)
  -- The record holds the digests of the foreign declarations its entries name, which an entry written without a read
  -- of its declaration would leave out of `used`.
  let usedAll := record.digests.foldl (fun u (n, _) => u.insert n) used
  -- A reader that refused a descriptor (`EnvExtension.refuseDescriptor`) read nothing; naming the refusal here keeps the
  -- module and its importers from being kept (LINUX-2693).
  let sealedReads := (sealedReadsOf env nodes usedAll (drop := ← sealedDropTest) ++
    (← usageRefusedNames).map (`refusedDescriptor ++ ·)).qsort Name.quickLt
  let usedMods := moduleUsed env usedAll nodes
  -- Before `resolvedNames`, as `moduleUsed`: its resolver lookups reach `.resolved`.
  let bodyReadMods := bodyReadDigests env bodyReads
  let reads ← readDigests env snapshot usedMods opts
  let readsE := exportedReads env usedMods reads
  let ownExts? := extDigestsExt.getStateRaw env
  let ownExt? := ownExts?.map (·.1)
  let ownExt := ownExt?.getD {}
  let exported? := match ownExts?.bind (·.2), (providesExt.getStateRaw env).bind (·.2), recordE?,
      (ext.getStateRaw (asyncMode := .mainOnly) env).localExported? with
    | some rd, some pr, some r, some (ownE, _) => some (rd, pr, r, ownE)
    | _, _, _, _ => none
  -- Before `resolvedNames`: like those of the table record (`setLocalDigests`), the closure digests' resolver lookups
  -- reach `.resolved`.
  let ownMap : Std.HashMap Name Digest := own.foldl (fun m (n, d) => m.insert n d) {}
  let closures := importClosures env (s.closureDigestOf env ownMap)
  let closure := closureDigest env closures record.digest
  let closureParts := closurePartsOf env.header.moduleNames (closures.tableParts[·]?) record.parts
  let resolvedAll ← allResolved
  -- the constructs that made the whole reads (LINUX-4034): of the name map and of each header read
  let allConstructs ← resolvedAllConstructs
  let headerCs ← headerConstructs
  -- Every name whose resolution can reach an output: used, looked up, referred to by a node, an imported kernel
  -- constant several modules declare (`moduleUsed`), or a prefix whose attributes the compiler reads with one of those
  -- (`internalPrefixes`). `resolvedGroups` looks up only these. Each distinct name's prefixes are added once, when the
  -- name is first inserted (`addInternalPrefixes`). Read after `moduleUsed`, whose lookups of the names derived from
  -- the used ones (`derivedReads`) it must keep: a derived name that no module provides yet rebuilds the module once one
  -- does. The walk of `readDigests` records no name (`reachedByRefs`).
  let looked ← resolvedNames
  let add (s : NameHashSet) (n : Name) : NameHashSet :=
    let (had, s) := (s : Std.HashSet Name).containsThenInsert n
    if had then s else addInternalPrefixes s n
  let names := looked.foldl add (Std.HashSet.emptyWithCapacity looked.size : Std.HashSet Name)
  let names := nodes.foldl (fun s n => n.refs.foldl add s) (used.foldl add names)
  let names := env.getImportedKernelDuplicatesRaw.foldl (add · ·.1) names
  let resolved := encodeResolved (resolvedGroups env names)
  writeFileReplacing (path.withExtension "resolved") resolved
  -- The JSON object `Json.mkObj` would build of these fields, printed as `Json.compress` prints it: keys in sorted
  -- order, no whitespace.
  let pair (acc : String) (nd : Name × Digest) : String :=
    (digestJsonInto ((nameJsonInto (acc.push '[') nd.1).push ',') nd.2).push ']'
  let usedJsonInto (acc : String) (mc : Name × Array (Name × Digest)) : String :=
    (arrayJsonInto ((nameJsonInto (acc.push '[') mc.1).push ',') mc.2 pair).push ']'
  -- Each workspace module the compile loaded (one the setup gave artifacts for, `workspace`, or one with digests), in
  -- load order, with its effective import (whether it was loaded with data, or for its IR only), its imports as its
  -- header lists them (`importsDigest`) and its compiler-table digest as this compile computed it (`importClosures`):
  -- Lake's check of the closure of a module whose closure holds a `module` file, which an importer's own closure need
  -- not compose of its imports' closures. A module loaded for its IR only (a `meta` import over a private one) has a
  -- row without data, and Lake pins it whole; a workspace module of Lake's closure without a row was not loaded at all.
  -- Only such a closure has rows: Lake checks any other one through its imports' closures, and a row per module would
  -- cost every record its closure's size.
  let moduleData := env.header.moduleDataSealed.get
  let loadedRows := env.header.moduleNames.zipIdx.filter fun (m, i) => s.hasEntries i || workspace.contains m
  let flatRows := if env.header.isModule || loadedRows.any (fun (_, i) => moduleData[i]?.any (·.isModule)) then
      loadedRows else #[]
  -- A planted defect for the key's row check (`tests/lake/tests/usekeyPart`), never set in a real build:
  -- `LEAN_USAGE_ROWS_PLANT=table` records every closure row's compiler-table digest changed, in the `.usage` and in the
  -- part of the key alike; `part` changes only the part's digests of the rows (`writeUsekeyPart`)
  let rowsPlant := (← IO.getEnv "LEAN_USAGE_ROWS_PLANT").getD ""
  let tableOf (m : Name) : Option Digest :=
    closures.tables[m]?.map fun d => if rowsPlant == "table" then ⟨d.hi ^^^ 1, d.lo⟩ else d
  let flatRow (acc : String) (mi : Name × Nat) : String :=
    let (m, i) := mi
    let imp := env.header.modules[i]!
    let acc := nameJsonInto (acc.push '[') m ++
      s!",{imp.isExported},{imp.importAll},{imp.hasData},{irPhasesCode imp.irPhases},{imp.hasIR},"
    let acc := match moduleData[i]? with
      | some d => digestJsonInto acc (importsDigest d.isModule d.imports)
      | none => acc ++ "null"
    let acc := acc.push ','
    let acc := match tableOf m with
      | some d => digestJsonInto acc d
      | none => acc ++ "null"
    acc.push ']'
  let closureFlatJson := arrayJsonInto "" flatRows flatRow
  let digested := digestedModules env
  let importedClosures := (env.header.imports.map (·.module)).qsort Name.quickLt |>.eraseReps |>.filterMap fun m =>
    (m, ·) <$> closures.direct[m]?
  let importedDigests := imported (extraMods.map (·.module)) s.importedModuleDigest?
  let importsD := importsDigest env.header.isModule env.header.imports
  let specKeys := ownSpecKeys env
  let lookedUp := specLookups env lookups
  let mut out := digestJsonInto "{\"closure\":" closure
  out := out ++ ",\"closureFlat\":" ++ closureFlatJson
  -- the closure's parts (LINUX-4034): `[order, [one digest per table part, in the order of `tableParts`]]`
  out := (arrayJsonInto ((digestJsonInto (out ++ ",\"closureParts\":[") closureParts.1).push ',') closureParts.2
    digestJsonInto).push ']'
  out := arrayJsonInto (out ++ ",\"digested\":") digested pair
  out := arrayJsonInto (out ++ ",\"digestedE\":") readsE.digested pair
  -- A `module` file's view for importers that load only its exported level, under the names of the private view's
  -- fields that `Lake.UsageImport` reads.
  if let some (rd, pr, r, ownE) := exported? then
    out := digestJsonInto (out ++ ",\"exported\":{\"closure\":") closure
    out := arrayJsonInto (out ++ ",\"extDecls\":") rd.extDecls twoNameDigestJsonInto
    out := arrayJsonInto (out ++ ",\"extInsts\":") rd.extInsts pair
    out := arrayJsonInto (out ++ ",\"extMods\":") rd.extMods pair
    out := arrayJsonInto (out ++ ",\"extScopes\":") rd.extScopes twoNameDigestJsonInto
    out := arrayJsonInto (out ++ ",\"extTrees\":") rd.extTrees treeExportJsonInto
    out := digestJsonInto (out ++ ",\"headerDigest\":") rd.headerDigest
    out := out ++ ",\"importedClosures\":[]"
    out := digestJsonInto (out ++ ",\"imports\":") (importsDigest env.header.isModule env.header.imports)
    out := arrayJsonInto (out ++ ",\"indirect\":") indirect nameJsonInto
    out := digestJsonInto (out ++ ",\"moduleDigest\":") (moduleDigestOf ownE)
    out := arrayJsonInto (out ++ ",\"own\":") ownE pair
    out := arrayJsonInto (out ++ ",\"ownTheorems\":") rd.ownTheorems pair
    out := arrayJsonInto ((arrayJsonInto (out ++ ",\"provides\":[") pr.1 nameJsonInto).push ',') pr.2
      nameJsonInto |>.push ']'
    out := digestJsonInto (out ++ ",\"providesDigest\":") (providesDigestOf pr indirect)
    out := arrayJsonInto (out ++ ",\"specKeys\":") (exportedSpecKeys env) fun acc (d, n) =>
      (nameJsonInto ((digestJsonInto (acc.push '[') d).push ',') n).push ']'
    out := (tableRecordJsonInto (out ++ ",\"table\":") r).push '}'
  out := arrayJsonInto (out ++ ",\"extDecls\":") ownExt.extDecls twoNameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"extInsts\":") ownExt.extInsts pair
  out := arrayJsonInto (out ++ ",\"extMods\":") ownExt.extMods pair
  out := arrayJsonInto (out ++ ",\"extScopes\":") ownExt.extScopes twoNameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"extTrees\":") ownExt.extTrees treeExportJsonInto
  out := arrayJsonInto (out ++ ",\"extra\":") extraMods fun acc u =>
    nameJsonInto (acc.push '[') u.module ++ (if u.isMeta then ",true]" else ",false]")
  -- Why each extra module was used (LINUX-4034): `[module, kind, declaration]`, kind `machinery` (the module itself),
  -- `declaration` (one declaration's data, named), `indirect` (a module that gave that declaration an attribute), or
  -- `compiler-code` (every imported module, as code or a unification hint ran: `compilerCode`).
  let extraSet : NameSet := extraMods.foldl (·.insert ·.module) {}
  let extraUses := (extraKinds.filter fun (m, _, _) => extraSet.contains m) ++
    (if compilerCode || importedHint then (extraMods.map (·.module)).eraseReps.map (·, "compiler-code", Name.anonymous)
     else #[])
  out := arrayJsonInto (out ++ ",\"extraUses\":") extraUses fun acc (m, k, d) =>
    let acc := (nameJsonInto (acc.push '[') m).push ','
    (nameJsonInto ((acc ++ (Json.str k).compress).push ',') d).push ']'
  out := arrayJsonInto (out ++ ",\"found\":") reads.found twoNameDigestJsonInto
  out := out ++ ",\"foundAll\":"
  out := reads.foundAll.elim (out ++ "null") (digestJsonInto out)
  out := arrayJsonInto (out ++ ",\"foundE\":") readsE.found twoNameDigestJsonInto
  out := digestJsonInto (out ++ ",\"headerDigest\":") ownExt.headerDigest
  out := arrayJsonInto (out ++ ",\"importedClosures\":") importedClosures pair
  out := arrayJsonInto (out ++ ",\"importedDigests\":") importedDigests pair
  out := digestJsonInto (out ++ ",\"imports\":") importsD
  out := arrayJsonInto (out ++ ",\"indirect\":") indirect nameJsonInto
  out := arrayJsonInto (out ++ ",\"librarySimprocs\":") reads.librarySimprocs fun acc (n, m) =>
    (nameJsonInto ((nameJsonInto (acc.push '[') n).push ',') m).push ']'
  out := digestJsonInto (out ++ ",\"moduleDigest\":") (moduleDigestOf own)
  let exhausted ← Core.heartbeatExhausted
  -- A compile whose header loaded the imports in the language server's mode loads their server level, which no
  -- digests describe: its records never keep it.
  let noskip := incrLoaded || !reads.complete || ownExt?.isNone || exhausted || readsE.closureRead ||
    serverImports || recorderHeapFailure != 0
  out := out ++ ",\"noskip\":" ++ toString noskip
  out := arrayJsonInto (out ++ ",\"own\":") own pair
  -- the parts of each own constant (`constParts`, LINUX-4034), in `own`'s order; zero for a compiler-only name
  let partsOf (n : Name) : Digest := ((env.find? n).map (constParts env)).getD ⟨0, 0⟩
  out := arrayJsonInto (out ++ ",\"ownParts\":") own fun acc (n, _) => digestJsonInto acc (partsOf n)
  out := arrayJsonInto (out ++ ",\"ownTheorems\":") ownExt.ownTheorems pair
  out := arrayJsonInto ((arrayJsonInto (out ++ ",\"provides\":[") provides.1 nameJsonInto).push ',') provides.2
    nameJsonInto |>.push ']'
  out := digestJsonInto (out ++ ",\"providesDigest\":") (providesDigestOf provides indirect)
  out := arrayJsonInto (out ++ ",\"readDecls\":") reads.readDecls threeNameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"readDeclsE\":") readsE.readDecls threeNameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"readHeaders\":") reads.readHeaders pair
  out := arrayJsonInto (out ++ ",\"readHeadersE\":") readsE.readHeaders pair
  out := arrayJsonInto (out ++ ",\"readInstances\":") reads.readInstances pair
  out := arrayJsonInto (out ++ ",\"readModules\":") reads.readModules twoNameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"readModulesE\":") readsE.readModules twoNameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"readScopes\":") reads.readScopes twoNameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"readStates\":") reads.readStates pair
  out := arrayJsonInto (out ++ ",\"readTrees\":") reads.readTrees treeReadJsonInto
  out := out ++ ",\"recorderHeapFailure\":" ++
    if recorderHeapFailure == 0 then "null" else s!"\"recorder heap not reserved: {recorderHeapFailure}\""
  out := out ++ ",\"resolvedAll\":" ++ toString resolvedAll
  out := digestJsonInto (out ++ ",\"resolvedDigest\":") (Digest.ofBytes resolved)
  out := arrayJsonInto (out ++ ",\"sealedReads\":") sealedReads nameJsonInto
  -- Every read of the compile is in the raw sets, unless commands were reused from an `--incr-load` snapshot,
  -- imported-read recording is off, or the recorder heap was not reserved (whatever recorded then is not the record);
  -- a heartbeat exhaustion (`noskip`) leaves them complete.
  let recordedAll := !incrLoaded && usageReadsEnabled () && recorderHeapFailure == 0
  out := out ++ ",\"sealedReadsComplete\":" ++ toString recordedAll
  out := arrayJsonInto (out ++ ",\"specKeys\":") specKeys fun acc (d, n) =>
    (nameJsonInto ((digestJsonInto (acc.push '[') d).push ',') n).push ']'
  out := arrayJsonInto (out ++ ",\"specLookups\":") lookedUp fun acc (k, p) =>
    (digestJsonInto ((digestJsonInto (acc.push '[') k).push ',') p).push ']'
  out := tableRecordJsonInto (out ++ ",\"table\":") record
  out := treeQueriesJsonInto (out ++ ",\"treeQueries\":") reads.treeQueries
  out := arrayJsonInto (out ++ ",\"treeWhole\":") reads.treeWhole treeWholeJsonInto
  out := arrayJsonInto (out ++ ",\"uncovered\":") reads.uncovered treeUncoveredJsonInto
  out := arrayJsonInto (out ++ ",\"used\":") usedMods usedJsonInto
  -- the imported constants whose body a recorder saw read (LINUX-4034), and which body-read recorders were on: today
  -- the kernel's delta unfolds, as `.bodyreads` lists them; none when the records may miss reads
  out := arrayJsonInto (out ++ ",\"usedBodyReads\":") bodyReadMods fun acc (m, cs) =>
    (arrayJsonInto ((nameJsonInto (acc.push '[') m).push ',') cs fun acc (c, _) => nameJsonInto acc c).push ']'
  out := arrayJsonInto (out ++ ",\"usedBodyRecorders\":") (if recordedAll then #["kernel"] else #[]) fun acc s =>
    acc ++ (Json.str s).compress
  out := arrayJsonInto (out ++ ",\"usedE\":") readsE.used usedJsonInto
  -- the parts of each used constant as the compile saw it (`constParts`), in `used`'s order
  out := arrayJsonInto (out ++ ",\"usedParts\":") usedMods fun acc (_, cs) =>
    arrayJsonInto acc cs fun acc (c, _) => digestJsonInto acc (partsOf c)
  out := out ++ ",\"version\":" ++ toString usageVersion
  -- The constructs that made each whole read (LINUX-4034): `[read, module, construct]`, read `resolved-all` (the name
  -- map; module null) or `header` (that module's ordered header), construct the syntax kind of the elaborating command
  -- or term (`resolvedAllConstructs`, `headerConstructs`). Sorted.
  let headerMods : NameSet := reads.readHeaders.foldl (·.insert ·.1) {}
  let constructRows : Array (String × Option Name × Name) :=
    (if resolvedAll then (allConstructs.qsort Name.quickLt).map ("resolved-all", none, ·) else #[]) ++
      ((headerCs.filter (headerMods.contains ·.1)).qsort (fun a b => Name.quickLt a.1 b.1 ||
        (a.1 == b.1 && Name.quickLt a.2 b.2))).map fun (m, k) => ("header", some m, k)
  out := (arrayJsonInto (out ++ ",\"wholeConstructs\":") constructRows fun acc (r, m?, k) =>
    let acc := (acc.push '[' ++ (Json.str r).compress).push ','
    let acc := (match m? with | some m => nameJsonInto acc m | none => acc ++ "null").push ','
    (nameJsonInto acc k).push ']').push '}'
  let body := arrayJsonInto "{\"bodyReads\":" bodyReadMods fun acc (m, cs) =>
    (arrayJsonInto ((nameJsonInto (acc.push '[') m).push ',') cs pair).push ']'
  let body := (body ++ ",\"complete\":" ++ toString recordedAll ++ ",\"version\":" ++ toString bodyReadsVersion).push '}'
  writeFileReplacing (path.withExtension "bodyreads") body.toUTF8
  let usageBytes := out.toUTF8
  writeFileReplacing path usageBytes
  if let some part := part? then
    -- the fields of each row of `closureFlat` (`flatRow`) that the part's flags and digests take
    let rows := flatRows.map fun (m, i) =>
      let imp := env.header.modules[i]!
      { module := m, hasData := imp.hasData, hasIR := imp.hasIR, importAll := imp.importAll
        imports? := moduleData[i]?.map fun d => importsDigest d.isModule d.imports
        table? := tableOf m : UsekeyPartRow }
    let privateView : UsekeyPartView := {
      ext := ownExt, moduleDigest := moduleDigestOf own, own, provides
      providesDigest := providesDigestOf provides indirect, specKeys, table := record.digest
      ownParts := own.map fun (n, _) => (n, partsOf n), closureParts? := some closureParts }
    let exportedView? : Option UsekeyPartView := exported?.map fun (rd, pr, r, ownE) => {
      ext := rd, moduleDigest := moduleDigestOf ownE, own := ownE, provides := pr
      providesDigest := providesDigestOf pr indirect, specKeys := exportedSpecKeys env, table := r.digest }
    writeUsekeyPart part {
      usage := Digest.ofBytes usageBytes, isModule := env.header.isModule
      directImports := env.header.imports.map (·.module), closure, flatRows := rows
      digested, importedClosures, importedDigests, extra := extraMods.map (·.module), imports := importsD, indirect
      sealedReads, sealedReadsComplete := recordedAll, recorderHeapFailure, privateView, exported? := exportedView?
      noskip, used := usedMods, specLookups := lookedUp }

end Lean.ModuleUsage
