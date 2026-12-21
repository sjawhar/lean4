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

/-- The constants `c`'s kernel meaning depends on: those in its type and value, its inductive's block and
constructors, its recursor rules' right-hand sides, and its `implemented_by` target. The constants of its type
and value are `recorded`'s if it holds an equal type and value under `c`'s name (`recordedDeclConsts`). -/
def refs (env : Environment) (c : ConstantInfo) (recorded : NameMap DeclConsts := {}) : Array Name :=
  let s : NameSet := match c, recorded.find? c.name with
    | .axiomInfo _, some r | .defnInfo _, some r | .thmInfo _, some r | .opaqueInfo _, some r =>
      if r.type == c.type && r.value? == c.value? (allowOpaque := true) then r.consts
      else c.getUsedConstantsAsSet
    | _, _ => c.getUsedConstantsAsSet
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
  /-- Per imported module, its digest payload: empty if its `.olean` carries no digests (written without
  `lean --usage`, or by a toolchain without this extension); otherwise its `Markers.entries`, then its digests
  sorted by name. -/
  importedModuleEntries : Array (Array (Name × Digest)) := #[]
  /-- The current module's digests and markers, if `setLocalDigests` stored them for the `.olean` write. -/
  localDigests? : Option (Array (Name × Digest) × Markers) := none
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

/-- Private, so that a module's code cannot rewrite the digests it sees for its imports. -/
private builtin_initialize ext : PersistentEnvExtension (Name × Digest) (Name × Digest) State ←
  registerPersistentEnvExtensionWithPolicy (usagePolicy := { stateImports := false, moduleEntries := false, pureImport := some true }) {
    mkInitial := pure {}
    addImportedFn := fun es => pure { importedModuleEntries := es }
    addEntryFn := fun s _ => s
    -- Private level only: digests cover private constants and unexposed bodies, which must not change the
    -- exported `.olean` of a `module` file. Non-module files are written and read at the private level.
    exportEntriesFnEx := fun _ s =>
      let es := s.localDigests?.elim #[] fun (own, markers) => markers.entries ++ own
      { exported := #[], server := #[], «private» := es }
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
level at which a non-`module` file is written and read. A `module` file's bytes are pinned by Lake's `modsysHash`. -/
def ownProvides (env : Environment) : Array Name × Array Name :=
  let priv := env.setExporting false
  let kernel := priv.toKernelEnv.constants.foldStage2 (fun ns n _ => ns.push n) #[]
  (kernel.qsort Name.quickLt, (irExtraConstNames priv .private).qsort Name.quickLt)

/-- The imported declarations the current module gives a non-local attribute (`indirectModUseExt`), sorted: an
importer that records an extra module use of one of them (`recordExtraModUseFromDecl`) records this module too. -/
def ownIndirect (env : Environment) : Array Name :=
  ((indirectModUseExt.getEntries env).toArray.map (·.declName)).qsort Name.quickLt |>.eraseReps

/-- A digest of a module's `ownProvides` and `ownIndirect`, which its `.olean` carries (`Markers.provides`) and its
`.usage` records. -/
def providesDigestOf (provides : Array Name × Array Name) (indirect : Array Name) : Digest :=
  (({} : Enc).array provides.1 Enc.name |>.array provides.2 Enc.name |>.array indirect Enc.name).finish

/-- The current module's `ownProvides` once `setLocalDigests` stored them, exported as the two arrays. Private level
only, as `ext`. -/
private builtin_initialize providesExt :
    PersistentEnvExtension (Array Name) (Array Name) (Option (Array Name × Array Name)) ←
  registerPersistentEnvExtensionWithPolicy (usagePolicy := { stateImports := false, moduleEntries := false, pureImport := some true }) {
    mkInitial := pure none
    addImportedFn := fun _ => pure none
    addEntryFn := fun s _ => s
    exportEntriesFnEx := fun _ s =>
      { exported := #[], server := #[], «private» := s.elim #[] fun (k, e) => #[k, e] }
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
def ownConsts (env : Environment) (recorded : NameMap DeclConsts := {}) :
    Array (Name × ConstantInfo × Array Name) :=
  env.checked.get.constants.foldStage2 (fun cs n ci => cs.push (n, ci, refs env ci recorded)) #[]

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
names and local digests with the name and digest of every node outside it that they refer to (tagged absent if
it has no digest). -/
private def compute (env : Environment) (s : State) (nodes : Array Node) : Array (Name × Digest) := Id.run do
  let byName : Std.HashMap Name Node := nodes.foldl (fun m n => m.insert n.name n) {}
  let sccs := SCC.scc (nodes.map (·.name)).toList fun n => byName[n]!.refs.toList.filter byName.contains
  let mut out : Std.HashMap Name Digest := {}
  for scc in sccs do
    let members := NameSet.ofList scc
    let d := ({} : Enc).array (scc.toArray.qsort Name.quickLt) (fun e m =>
      let node := byName[m]!
      e.name m |>.digest node.localDigest |>.array (node.refs.filter (!members.contains ·)) fun e r =>
        e.name r |>.opt (out[r]? <|> s.digestOf env r) Enc.digest) |>.finish
    for m in scc do out := out.insert m d
  return (nodes.map fun n => (n.name, out[n.name]!)).qsort fun a b => Name.quickLt a.1 b.1

/-- `localDigests` of `nodes`, which the usage writer computed (`ownNodes`): private, as other nodes would read the
digests of the imported declarations they name unrecorded. -/
private def localDigestsOf (env : Environment) (nodes : Array Node) : Array (Name × Digest) :=
  compute env (state env) nodes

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
exports at the private level, which is where the module's digests are (`ext`). -/
private def TableEntries.ofExports (env : Environment) : TableEntries where
  csimp := (Compiler.CSimp.ext.ext.exportedEntriesRaw env).«private»
  insts := (Meta.instanceExtension.ext.exportedEntriesRaw env).«private»
  reds := (reducibilityExtraExt.ext.exportedEntriesRaw env).«private»
  classes := (PersistentEnvExtension.exportedEntriesRaw classExtension env).«private»
  passes := (Compiler.LCNF.passManagerExt.exportedEntriesRaw env).«private»
  folders := (Compiler.LCNF.Simp.ConstantFold.folderExt.exportedEntriesRaw env).«private»
  hints := (Meta.unificationHintExtension.ext.exportedEntriesRaw env).«private»
  matchers := (PersistentEnvExtension.exportedEntriesRaw Meta.Match.Extension.extension env).«private»
  metas := declMetaExportedEntries env

/-- A digest of one module's entries in the cross-module compiler tables (`t`): `@[csimp]` replacements, instances
and classes declared for another module's declaration, reducibility set for another module's declaration,
unification hints, `@[cpass]` installers and constant folders, each hint (with its discrimination-tree keys),
installer and folder with its declaration's digest, matcher info and IR meta marks written for another module's
declaration, and its derived constants for another module's base with their digests (`foreignDerivedConsts`).
`kernel` is the module's kernel constants (`ownProvides`) and `ownDigest` its digests: which declarations are the
module's own comes from `kernel` alone, and an own declaration's digest from `ownDigest`. `digestOf` gives another
module's declaration's digest, through the resolver of the module that computes the digest.

Generic in the monad so that `TableRecord.ofExports` can record each name it asks `digestOf` about with the answer:
the result depends on nothing but `t`, `kernel`, `ownDigest` and those answers. -/
@[specialize] private def tableDigestM {m : Type → Type} [Monad m] (t : TableEntries) (kernel : Array Name)
    (ownDigest : Name → Option Digest) (digestOf : Name → m (Option Digest)) : m Digest := do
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
  return ({} : Enc)
    |>.array t.csimp (scopedEnc fun e (c : Compiler.CSimp.Entry) =>
      let ⟨fromDeclName, toDeclName, thmName⟩ := c
      e.name fromDeclName |>.name toDeclName |>.name thmName)
    |>.array insts (scopedEnc instanceEntryEnc)
    |>.array t.reds (scopedEnc fun e ((n, st) : Name × ReducibilityStatus) => reducibilityEnc (e.name n) st)
    |>.array classes (fun e c =>
      let ⟨name, outParams, outLevelParams⟩ := c
      e.name name |>.nats outParams |>.nats outLevelParams)
    |>.array passes digestEnc
    |>.array folders (fun e (declName, n, d) => digestEnc (e.name declName) (n, d))
    |>.array hints (fun e (x, d) => scopedEnc (fun e (h : Meta.UnificationHintEntry) =>
      digestEnc (e.array h.keys discrKeyEnc) (h.val, d)) e x)
    |>.array matchers (fun e mt =>
      let ⟨name, info⟩ := mt
      (matcherInfoEnc { e := e.name name } info).e)
    |>.array metas Enc.name
    |>.array derived digestEnc |>.finish

/-- The `tableDigestM` of imported module `i`'s entries (`TableEntries.ofModule`). Private, as it reads them
unrecorded, for the usage writer. -/
private def tableDigest (env : Environment) (i : ModuleIdx) (kernel : Array Name)
    (ownDigest digestOf : Name → Option Digest) : Digest :=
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
`digest` instead of computing it (`importedTableDigest`). -/
structure TableRecord where
  /-- `tableDigestM` of the module's exported entries (`TableEntries.ofExports`), kernel constants and digests, and
  these answers. -/
  digest : Digest
  /-- Each name `tableDigestM` asked `digestOf` about, in order, with the answer. -/
  digests : Array (Name × Option Digest)
  deriving Inhabited

/-- The current module's `TableRecord`, from its exported entries (`TableEntries.ofExports`), its kernel constants
`provides.1` (`ownProvides`) and its digests `own` (`localDigests`), answering `digestOf` as the module's own
`closureDigest` does (`State.closureDigestOf`). -/
private def TableRecord.ofExports (env : Environment) (own : Array (Name × Digest)) (provides : Array Name × Array Name) :
    TableRecord :=
  let ownMap : Std.HashMap Name Digest := own.foldl (fun m (n, d) => m.insert n d) {}
  let digestOf := (state env).closureDigestOf env ownMap
  let answer (n : Name) : StateM (Array (Name × Option Digest)) (Option Digest) := do
    let d := digestOf n
    modify (·.push (n, d))
    return d
  let (digest, digests) := (tableDigestM (TableEntries.ofExports env) provides.1 (ownMap[·]?) answer).run #[]
  { digest, digests }

/-- Private like `ext`, which holds the module's other digests. -/
private builtin_initialize tableExt : PersistentEnvExtension TableRecord TableRecord (Option TableRecord) ←
  registerPersistentEnvExtensionWithPolicy (usagePolicy := { stateImports := false, moduleEntries := false, pureImport := some true }) {
    mkInitial := pure none
    addImportedFn := fun _ => pure none
    addEntryFn := fun _ r => some r
    exportEntriesFnEx := fun _ r? => { exported := #[], server := #[], «private» := r?.toArray }
    asyncMode := .mainOnly
  }

/-- Module `i`'s `TableRecord`, if its `.olean` has one. Private, as it reads it unrecorded, for the usage writer. -/
private def tableRecord? (env : Environment) (i : ModuleIdx) : Option TableRecord :=
  (tableExt.getModuleEntriesRaw env i)[0]?

/-- Only the closure-valued metadata is persisted. The local declaration digests stay available
for the sidecar without duplicating them in the olean. -/
private builtin_initialize extDigestsExt :
    PersistentEnvExtension ImportReadDigests OwnReadDigests (Option OwnReadDigests) ←
  registerPersistentEnvExtensionWithPolicy (usagePolicy := { stateImports := false, moduleEntries := false, pureImport := some true }) {
    mkInitial := pure none
    addImportedFn := fun _ => pure none
    addEntryFn := fun _ d => some d
    exportEntriesFnEx := fun _ d =>
      { exported := #[], server := #[], «private» := d.toArray.map (·.toImportReadDigests) }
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

/-- Private-level exports, exactly as ordinary importers load them. Hashing forces thunks/tasks
before writeModule, while their user code can still record imported reads. All values, those of every extension, the
theorems and the instance groups, share one memo. -/
private def ownReadDigests (env : Environment) (own : Array (Name × Digest)) : IO OwnReadDigests := do
  -- the module's nodes: its kernel constants and the compiler-only names that fold into none (`ownNodes`)
  let nodes : NameHashSet := own.foldl (·.insert ·.1) {}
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
  let indexed ← indexedExtensions
  for ext in (← persistentEnvExtensionsRef.get) do
    let policy := ext.usagePolicy
    let ownKey? := if digestedOwnTables.contains ext.name && !compiledCodeTables.contains ext.name then
        (ext.entryKey?.map fun k e => some (k e)) <|> ownTableKey? ext.name
      else none
    unless policy.moduleEntries || ownKey?.isSome do continue
    let entries := (ext.exportedEntriesForOutput env).private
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
      if let some (some ix) := indexed[ext.name]? then
        let mut rows : Array (TreeEntryKeys × Nat) := #[]
        for e in entries do
          if let some k := ix.keys e then
            rows := rows.push (k, values.size)
            values := values.push (nonScalar e)
        treeRows := treeRows.push (ext.name, ix.kind, rows)
  let (vs, theoremRows) := env.checked.get.constants.foldStage2
    (fun (acc : Array NonScalar × Array (Name × Nat)) n ci =>
      match ci with
      | .thmInfo _ =>
        let (vs, rows) := acc
        -- the size before the push, which then finds `vs` unshared
        let rows := rows.push (n, vs.size)
        (vs.push (nonScalar ci), rows)
      | _ => acc) (values, #[])
  values := vs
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
  let entries := (Meta.instanceExtension.ext.exportedEntriesRaw env).private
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
    headerDigest := ownHeaderDigest env
    extMods := (modRows.map fun (e, i) => (e, digestAt i)).qsort nameDigestLt
    extDecls := (declRows.map fun (e, n, i) => (e, n, digestAt i)).qsort twoNameDigestLt
    extScopes := (scopeRows.map fun (e, ns, i) => (e, ns, digestAt i)).qsort twoNameDigestLt
    extInsts := insts.map fun (cls, i) => (cls, digestAt i)
    extTrees := (treeRows.map fun (e, kind, rows) => { ext := e, kind, entries := rows.map fun (k, i) =>
      { bucket := k.bucket, path := k.path, names := k.names, tree := k.tree, digest := digestAt i }
      : TreeExport }).qsort (Name.quickLt ·.ext ·.ext)
    ownTheorems := (exactRows.map fun (n, i) => (n, digestAt i)).qsort nameDigestLt }

/-- Stores `own` (`localDigests env`), the module's `ownProvides` and the digest of those with its `ownIndirect` for
the extensions to export, and its `TableRecord` for `tableExt`. Without it, the `.olean` carries no digests. `env` is
the environment the `.olean` is written from: the record holds the entries that `writeModule` exports from it. Each
value is a function of the module's own outputs and of digests its compile read; the module's `closureDigest` is
not among them (`writeUsage`). -/
@[noinline]
def setLocalDigests (env : Environment) (own : Array (Name × Digest)) (provides : Array Name × Array Name)
    (indirect : Array Name) : IO Environment := do
  let extensionDigests ← ownReadDigests env own
  let record := TableRecord.ofExports env own provides
  let env := tableExt.setState env (some record)
  let env := ext.modifyState (asyncMode := .mainOnly) env
    ({ · with localDigests? := some (own, { provides := providesDigestOf provides indirect }) })
  let env := providesExt.setState env (some provides)
  return extDigestsExt.addEntry env extensionDigests

/-- Imported module `i`'s `tableDigest` as an importer whose other modules' digests are `digestOf` computes it:
`i`'s kernel constants (`importedKernel`) and digests (`State.findAt?`) come from its `.olean`. Private, for the usage
writer. -/
private def computedTableDigest (env : Environment) (i : ModuleIdx) (digestOf : Name → Option Digest) : Digest :=
  tableDigest env i (importedKernel env i) ((state env).findAt? i) digestOf

/-- Whether `digestOf` answers each question of `r` as `r` does. -/
def TableRecord.holds (r : TableRecord) (digestOf : Name → Option Digest) : Bool :=
  r.digests.all fun (n, d) => digestOf n == d

/-- `computedTableDigest env i digestOf`: module `i`'s stored digest if its record holds (`TableRecord.holds`),
which then is that value (`tableDigestM` reads the same entries, kernel constants and digests and gets the same
answers), and computed otherwise. Private, for the usage writer. -/
private def importedTableDigest (env : Environment) (i : ModuleIdx) (digestOf : Name → Option Digest) : Digest :=
  match tableRecord? env i with
  | some r => if r.holds digestOf then r.digest else computedTableDigest env i digestOf
  | none => computedTableDigest env i digestOf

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

/-- The closure digests (`closureDigest`) that the current module computes from the imported `.olean` files. -/
private structure ImportClosures where
  /-- The digest of each imported module's cross-module compiler tables (`importedTableDigest`, answered by the current
  module's resolver), if its `.olean` carries digests. -/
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
  let mut tables : Std.HashMap Name Digest := {}
  for (m, i) in env.header.moduleNames.zipIdx do
    if s.hasEntries i then tables := tables.insert m (importedTableDigest env i digestOf)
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
      direct := direct.insert m (closureOf (closureOrder (importsOf m) importsOf) (tables[·]?) table)
  return { tables, direct }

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

/-- A name's identity in a module's `.resolved` sidecar (`encodeResolved`): the digest of its canonical encoding,
`(({} : Enc).name n).finish`, computed natively without building the buffer (`src/library/usage_digest.cpp`). Lean's
writer and Lake's check (`ResolvedTable.providerUnchanged`) both call it. -/
@[extern "lean_usage_resolved_id"]
opaque resolvedId (n : @& Name) : Digest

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

/-- For each key the current module looked up in the specialization cache (`lookups`), deduplicated and sorted,
its providers among the imported non-`module` files with digests (`specProviders`); Lake rebuilds the module when
one of these changes. Providers in modules without digests (the toolchain) are pinned by the Lean githash, those in
`module` files by Lake's `modsysHash`. -/
private def specLookups (env : Environment) (lookups : Array Expr) : Array (Digest × Digest) :=
  let keys := (lookups.foldl (·.insert <| specKeyDigest ·) ({} : Std.HashSet Digest)).toArray.qsort Digest.lt
  if keys.isEmpty then #[] else
  let s := state env
  -- once, unrecorded: the imported modules' own headers (`ModuleData.isModule`)
  let moduleData := env.header.moduleDataSealed.get
  specProviders keys <| env.header.moduleNames.zipIdx.filterMap fun (m, i) =>
    if s.hasEntries i && !(moduleData[i]?.any (·.isModule)) then
      some (m, specKeysOf (specCacheEntries env (some i)))
    else none

/-- The format version of the `.usage` sidecar and of its `.resolved` sidecar; Lake reads a sidecar of any other
version as absent. 21 adds `sealedReads` and `sealedReadsComplete` (`writeUsage`): the readers past the seal that
the compile named, and whether its record holds every read. 30 (LINUX-4034, Key 2) adds `extTrees`, `readTrees`,
`treeQueries`, `uncovered` and `treeWhole`: an indexed extension read by key is recorded by the queries made of each
of its trees, beside the whole digest; a read kept whole names why (`WholeCause`), and a self-check miss is listed. -/
def usageVersion : Nat := 30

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
  /-- The self-check's misses (`TreeUncovered`): each makes its extension a whole read (`readStates`). -/
  uncovered : Array TreeUncovered := #[]
  /-- Each indexed extension read whole, with why (`WholeCause`), sorted by extension. -/
  treeWhole : Array (Name × WholeCause) := #[]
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
  let covered ← profileitIO "usage reference closure" opts
    (reachedByRefs env s usedNames targets (usage.referenceWalkBudget.get opts) : IO NameHashSet)
  let row (m n : Name) (d : Digest) (exact : Option Digest) : Option (Name × Name × Digest) :=
    if usedNames.contains n || covered.contains n then exact.map fun e => (m, n, exactReadDigest e)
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
  -- No module row describes the usage writer's own tables, which it fills after `ownReadDigests`; `ModuleData.entries`
  -- does not record them, as the module data `EnvironmentHeader.moduleData` records covers them. A read of one through a
  -- generic accessor (`getModuleEntries`, `EnvExtension.getState`) records the table alone, so it is unvouched.
  let ownTables := #[ext.name, providesExt.name, tableExt.name, extDigestsExt.name]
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
  -- A read by key stands for a whole read only if no code outside the toolchain ran where it can see the keyed state (a
  -- simproc that is not builtin, a library's grind callback, a builtin table written after the seal) and the recorder
  -- kept every query, and the extension is registered once (`indexedExtensions`); otherwise it is read whole.
  let librarySimproc ← reads.treeSimprocs.anyM fun n => return !(← isToolchainSimproc n)
  let libraryCallback ← libraryObserver
  let keyedOk := reads.treeComplete && !librarySimproc && !libraryCallback
  let keyedCause : WholeCause :=
    if !reads.treeComplete then .bound else if librarySimproc then .librarySimproc else .libraryCallback
  -- Each indexed extension read whole, with why (`WholeCause`): a public getter, or a read by key that cannot stand.
  let mut treeWhole : Array (Name × WholeCause) := reads.states.filterMap fun e =>
    match indexed[e]? with
    | some (some _) => some (e, .publicGetter)
    | _ => none
  let (keyed₀, states₀, wholeKeyed) := reads.treeKeyed.foldl
    (init := ((#[] : Array IndexedExtension), reads.states, (#[] : Array (Name × WholeCause))))
    fun (ks, ss, ws) e =>
      if whole.contains e then (ks, ss, ws)
      else match indexed[e]? with
        | some (some ix) => if keyedOk then (ks.push ix, ss, ws) else (ks, ss.push e, ws.push (e, keyedCause))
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
    if uncovered.any (·.ext == ix.name) then (ks, ss.push ix.name) else (ks.push ix, ss)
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
    -- `imported` leaves out. Read raw, so the writer records no read of them.
    let toolchainModules := env.header.moduleNames.zipIdx.filter fun (_, i) => !s.hasEntries i
    let coreOf (ix : IndexedExtension) : Array TreeEntry := Id.run do
      let some pext := exts.find? (·.name == ix.name) | return #[]
      return toolchainModules.foldl (init := #[]) fun acc (_, i) =>
        (pext.getModuleEntriesRaw env i).foldl (init := acc) fun acc x =>
          match ix.keys x with
          | some k => acc.push
            { bucket := k.bucket, path := k.path, names := k.names, tree := k.tree, digest := unvouchedDigest }
          | none => acc
    let keptTrees := queries.trees.filter fun t => keyed.any (·.name == t.ext)
    out := { out with
      treeQueries := { queries with trees := keptTrees }
      readTrees := keyed.flatMap fun ix =>
        let idx := queries.indexFor ix.name
        let core := coreOf ix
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

/-- The members of `Lean.sealedDataReaders` that the compile named, taken from the raw sets before any name is left out
for want of a digest: `used` (the constants of its terms, and the declarations its IR interpreter ran, `usedNames`),
its nodes' references (their values, types and `implemented_by` targets) and `found` (its by-name reads); and, as
`extern.<symbol>`, each symbol of `Lean.sealedDataSymbols` that one of its own `@[extern]` declarations binds, or
that an inline extern pattern of one contains. Sorted. A compile that names none of them reads no import data past
the seal except through code outside its terms (FFI, `unsafeCast`). The writer writes it with `sealedReadsComplete`,
false when the raw sets may miss reads (an `--incr-load` run, or recording off). -/
def sealedReadsOf (env : Environment) (nodes : Array Node) (used : NameSet) (found : Array Name) : Array Name :=
  let readers : Std.HashSet Name := sealedDataReaders.foldl (fun s (m, u) => s.insert (mkPrivateNameCore m u)) {}
  let hit (acc : Std.HashSet Name) (n : Name) : Std.HashSet Name := if readers.contains n then acc.insert n else acc
  let acc := found.foldl hit (nodes.foldl (fun acc nd => nd.refs.foldl hit acc) (used.foldl hit {}))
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
definition-body rule (LINUX-2693, step 6b), whose own digests will cover statements alone. -/
@[noinline]
def writeUsage (env : Environment) (nodes : Array Node) (own : Array (Name × Digest))
    (provides : Array Name × Array Name) (indirect : Array Name) (used : NameSet) (lookups : Array Expr)
    (incrLoaded : Bool) (path : System.FilePath) (opts : Options) : IO Unit := do
  -- Before any bookkeeping: none of the writer's own reads may reach the usage data.
  let snapshot ← ReadSnapshot.take
  let bodyReads ← kernelBodyReads
  let byChecks ← extraModUsesByChecks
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
  -- the module's own table record, as `setLocalDigests` stored it, whose digest the closure digest takes
  let record := match tableExt.getStateRaw env with
    | some r => r
    | none => TableRecord.ofExports env own provides
  -- The record holds the digests of the foreign declarations its entries name, which an entry written without a read
  -- of its declaration would leave out of `used`.
  let usedAll := record.digests.foldl (fun u (n, _) => u.insert n) used
  let sealedReads := sealedReadsOf env nodes usedAll snapshot.found
  let usedMods := moduleUsed env usedAll nodes
  -- Before `resolvedNames`, as `moduleUsed`: its resolver lookups reach `.resolved`.
  let bodyReadMods := bodyReadDigests env bodyReads
  let reads ← readDigests env snapshot usedMods opts
  let ownExt? := extDigestsExt.getStateRaw env
  let ownExt := ownExt?.getD {}
  -- Before `resolvedNames`: like those of the table record (`setLocalDigests`), the closure digests' resolver lookups
  -- reach `.resolved`.
  let ownMap : Std.HashMap Name Digest := own.foldl (fun m (n, d) => m.insert n d) {}
  let closures := importClosures env (s.closureDigestOf env ownMap)
  let closure := closureDigest env closures record.digest
  let resolvedAll ← allResolved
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
  let mut out := digestJsonInto "{\"closure\":" closure
  out := arrayJsonInto (out ++ ",\"digested\":") (digestedModules env) pair
  out := arrayJsonInto (out ++ ",\"extDecls\":") ownExt.extDecls twoNameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"extInsts\":") ownExt.extInsts pair
  out := arrayJsonInto (out ++ ",\"extMods\":") ownExt.extMods pair
  out := arrayJsonInto (out ++ ",\"extScopes\":") ownExt.extScopes twoNameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"extTrees\":") ownExt.extTrees treeExportJsonInto
  out := arrayJsonInto (out ++ ",\"extra\":") extraMods fun acc u =>
    nameJsonInto (acc.push '[') u.module ++ (if u.isMeta then ",true]" else ",false]")
  out := arrayJsonInto (out ++ ",\"found\":") reads.found twoNameDigestJsonInto
  out := out ++ ",\"foundAll\":"
  out := reads.foundAll.elim (out ++ "null") (digestJsonInto out)
  out := digestJsonInto (out ++ ",\"headerDigest\":") ownExt.headerDigest
  out := arrayJsonInto (out ++ ",\"importedClosures\":")
    ((env.header.imports.map (·.module)).qsort Name.quickLt |>.eraseReps |>.filterMap fun m =>
      (m, ·) <$> closures.direct[m]?) pair
  out := arrayJsonInto (out ++ ",\"importedDigests\":")
    (imported (extraMods.map (·.module)) s.importedModuleDigest?) pair
  out := arrayJsonInto (out ++ ",\"indirect\":") indirect nameJsonInto
  out := digestJsonInto (out ++ ",\"moduleDigest\":") (moduleDigestOf own)
  let exhausted ← Core.heartbeatExhausted
  out := out ++ ",\"noskip\":" ++ toString (incrLoaded || !reads.complete || ownExt?.isNone || exhausted)
  out := arrayJsonInto (out ++ ",\"own\":") own pair
  out := arrayJsonInto (out ++ ",\"ownTheorems\":") ownExt.ownTheorems pair
  out := arrayJsonInto ((arrayJsonInto (out ++ ",\"provides\":[") provides.1 nameJsonInto).push ',') provides.2
    nameJsonInto |>.push ']'
  out := digestJsonInto (out ++ ",\"providesDigest\":") (providesDigestOf provides indirect)
  out := arrayJsonInto (out ++ ",\"readDecls\":") reads.readDecls threeNameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"readHeaders\":") reads.readHeaders pair
  out := arrayJsonInto (out ++ ",\"readInstances\":") reads.readInstances pair
  out := arrayJsonInto (out ++ ",\"readModules\":") reads.readModules twoNameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"readScopes\":") reads.readScopes twoNameDigestJsonInto
  out := arrayJsonInto (out ++ ",\"readStates\":") reads.readStates pair
  out := arrayJsonInto (out ++ ",\"readTrees\":") reads.readTrees treeReadJsonInto
  out := out ++ ",\"resolvedAll\":" ++ toString resolvedAll
  out := digestJsonInto (out ++ ",\"resolvedDigest\":") (Digest.ofBytes resolved)
  out := arrayJsonInto (out ++ ",\"sealedReads\":") sealedReads nameJsonInto
  -- Every read of the compile is in the raw sets, unless commands were reused from an `--incr-load` snapshot or
  -- imported-read recording is off; a heartbeat exhaustion (`noskip`) leaves them complete.
  let recordedAll := !incrLoaded && usageReadsEnabled ()
  out := out ++ ",\"sealedReadsComplete\":" ++ toString recordedAll
  out := arrayJsonInto (out ++ ",\"specKeys\":") (ownSpecKeys env) fun acc (d, n) =>
    (nameJsonInto ((digestJsonInto (acc.push '[') d).push ',') n).push ']'
  out := arrayJsonInto (out ++ ",\"specLookups\":") (specLookups env lookups) fun acc (k, p) =>
    (digestJsonInto ((digestJsonInto (acc.push '[') k).push ',') p).push ']'
  out := treeQueriesJsonInto (out ++ ",\"treeQueries\":") reads.treeQueries
  out := arrayJsonInto (out ++ ",\"treeWhole\":") reads.treeWhole treeWholeJsonInto
  out := arrayJsonInto (out ++ ",\"uncovered\":") reads.uncovered treeUncoveredJsonInto
  out := arrayJsonInto (out ++ ",\"used\":") usedMods fun acc (m, cs) =>
    (arrayJsonInto ((nameJsonInto (acc.push '[') m).push ',') cs pair).push ']'
  out := (out ++ ",\"version\":" ++ toString usageVersion).push '}'
  let body := arrayJsonInto "{\"bodyReads\":" bodyReadMods fun acc (m, cs) =>
    (arrayJsonInto ((nameJsonInto (acc.push '[') m).push ',') cs pair).push ']'
  let body := (body ++ ",\"complete\":" ++ toString recordedAll ++ ",\"version\":" ++ toString bodyReadsVersion).push '}'
  writeFileReplacing (path.withExtension "bodyreads") body.toUTF8
  writeFileReplacing path out.toUTF8

end Lean.ModuleUsage
