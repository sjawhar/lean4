import Lake
/-!
`Lake.UsageDecide.decidePure` over facts at hand (LINUX-2693): a name that a record row mentions is refused by what the
build says it is (`Facts.kind`) before its record is asked for (`Facts.view`). A provider that left the decided module's
import closure is named as such, not as a module without a current record. Lake's own build cannot show this path: the
module's closure check refuses first (`its import closure changed`), so it is reached only when the closure check passes.
The facts below pass every check before the `used` rows, which the `keep` control shows.
-/
open Lean Lake Lake.UsageDecide

def d (n : Nat) : ModuleUsage.Digest := ⟨n.toUInt64 + 1, 7⟩

/-- The current record of `Fix.A`, the one direct import: it provides `Fix.a`, and its compile imported nothing. -/
def impA : UsageImport := {
  moduleDigest := d 1, closure := d 2, importedClosures := #[], own := ({} : NameMap _).insert `Fix.a (d 5),
  providesDigest := d 3, provides := (#[`Fix.a], #[]), indirect := #[],
  providedIds := .mk fun _ => #[], indirectIds := .mk fun _ => #[], kernelLows := .mk fun _ => #[],
  specKeys := #[], sealedReads := #[], sealedReadsComplete := true, imports := d 20, table := d 21 }

/-- `Fix.R`'s last compile: it used `used`, and `Fix.A` provided what it provides now. -/
def usageOf (used : Array (Name × Array (Name × ModuleUsage.Digest))) : UsageSidecar := {
  noskip := false, moduleDigest := d 10, closure := d 11, closureParts := (d 14, #[d 15]),
  digested := #[(`Fix.A, d 3)], importedClosures := {},
  importedDigests := {}, own := {}, ownParts := {}, used, usedParts := #[], extra := #[], resolvedDigest := d 12,
  resolvedAll := false,
  sealedReads := #[], sealedReadsComplete := true, providesDigest := d 13, provides := (#[], #[]), indirect := #[],
  specKeys := #[], specLookups := #[], found := #[], foundAll := none, readDecls := #[], readModules := #[],
  readScopes := #[], readStates := #[], readInstances := #[], readHeaders := #[], imports := d 14, table := d 15,
  closureFlat := #[], exported? := none, usedE := #[], foundE := #[], readDeclsE := #[], readModulesE := #[],
  readHeadersE := #[], digestedE := #[], uncovered := #[], treeWhole := #[], extraUses := #[], wholeConstructs := #[],
  usedBodyReads := #[], usedBodyRecorders := #[], readTrees := #[], treeQueries := {} }

/-- The facts of `Fix.R`, whose closure is `Fix.A` alone and unchanged, with `kindP` for what `Fix.P` is. -/
def factsOf (used : Array (Name × Array (Name × ModuleUsage.Digest))) (kindP : ModuleKind) : Facts Id :=
  let f : Facts Id := {
    module := `Fix.R, eligible := .ok ()
    closure := #[{name := `Fix.A, isModuleFile := false, workspace := true}]
    directImports := #[{module := `Fix.A, importAll := some false, workspace := true}]
    binding := .ok (), modsys := .ok (), closureChangedFast := false, recordedClosure := default
    recordedFlat := false
    recordedClosureParts := none, recordedJoin := none
    usage := .ok (usageOf used)
    view := fun m => if m == `Fix.A then some impA else none
    viewE := fun _ => none
    kind := fun m => if m == `Fix.A then .closure else if m == `Fix.P then kindP else .toolchain
    extraRecorded := fun _ => none, extraOlean := fun _ => true, prefetch := fun _ => pure ()
    importOrder := #[`Fix.A], resolved := none, modsysKernel := fun ms => ms.map fun _ => some #[]
    toolchainKernel := some #[] }
  -- the recorded closure is the current one, so the closure check passes
  { f with recordedClosure := (currentClosure f).getD default }

def usedP : Array (Name × Array (Name × ModuleUsage.Digest)) := #[(`Fix.P, #[(`Fix.p, d 7)])]

-- control: the same facts with a row that names `Fix.A` and its unchanged constant keep the module
#guard decidePure (factsOf #[(`Fix.A, #[(`Fix.a, d 5)])] .otherWorkspace) == .keep

-- the provider left the closure: named as such, with its site
#guard decidePure (factsOf usedP .otherWorkspace) ==
  .compile {rule := "left-closure", module? := `Fix.P} "Fix.P, whose constants it used, is no longer in its import closure"

-- control: a module of the closure without a current record keeps today's reason
#guard decidePure (factsOf usedP .closure) ==
  .compile {rule := "no-current-record", module? := `Fix.P, artifact? := ".usage"}
    "Fix.P, whose constants it used, has no current usage record"

-- a name the caller cannot place compiles too
#guard decidePure (factsOf usedP .unknown) ==
  .compile {rule := "unknown-module", module? := `Fix.P}
    "Fix.P, whose constants it used, is neither in its import closure nor in the toolchain"

-- a toolchain module's row is skipped, as Lake skips a module it does not compile
#guard decidePure (factsOf usedP .toolchain) == .keep

-- the closure check refuses before any row, with the closure join off (`joinOff`): Lake's own build answered this way
-- for a provider that left (no direct import's closure parts are recorded here, so which part changed is `uncomputed`,
-- never `closure-both`)
def joinOff : Array ModuleUsage.UsageKey := #[.closureJoin]
#guard decidePure { factsOf usedP .otherWorkspace with recordedClosure := d 99, keysOff := joinOff } ==
  .compile {rule := "closure-changed", cause? := some "uncomputed"}
    "its import closure changed, or a direct import has no usage record that shows its closure, so a name it looked up, \
      used or referred to may resolve elsewhere"
-- a direct import with no current record shows no closure (`currentClosure` is none): its own cause,
-- `closure-unrecorded`, mapped to no key (not `uncomputed`)
#guard (match decidePure { factsOf usedP .otherWorkspace with view := fun _ => none, keysOff := joinOff } with
    | .compile s _ => (s.rule, s.cause?, s.tables?)
    | .keep => ("keep", none, none)) == ("closure-changed", some "closure-unrecorded", none)
-- With the closure join (LINUX-4034, on by default), a changed closure is no refusal: a key without the join's record
-- compiles at its `unrecorded` fallback, and one with it reaches the rows, where the provider that left is named
#guard (match decidePure { factsOf usedP .otherWorkspace with recordedClosure := d 99 } with
    | .compile s _ => (s.rule, s.cause?)
    | .keep => ("keep", none)) == ("closure-join", some "unrecorded")
def joinA : JoinRecord := {tables := joinTables #[(`Fix.A, impA)], roots := #[]}
#guard (match decidePure { factsOf usedP .otherWorkspace with recordedClosure := d 99, recordedJoin := some joinA } with
    | .compile s _ => (s.rule, s.module?)
    | .keep => ("keep", none)) == ("left-closure", some `Fix.P)
-- ... and the same closure with `Fix.A`'s tables changed compiles at the join's `tables` fallback
#guard (match decidePure { factsOf usedP .otherWorkspace with
      recordedClosure := d 99, recordedJoin := some {joinA with tables := d 77} } with
    | .compile s _ => (s.rule, s.cause?)
    | .keep => ("keep", none)) == ("closure-join", some "tables")

-- The toolchain index across decisions (round 3's review): a walk skips the modules of the current decision's closure,
-- so the walk of decision A, whose closure held `Fix.W`, read the toolchain root `Fix.T` but not `Fix.W`, which `Fix.T`
-- imports. Decision B's closure does not hold `Fix.W`, so its walk reads it, and `Fix.W` declares `Fix.w`, which `Fix.C`
-- now declares too. The index built from A's walk must not let B skip its walk: B decides with the index as without it.
def impC : UsageImport := {impA with provides := (#[`Fix.w], #[]), providesDigest := d 30}
/-- Decision B's walk: the root `Fix.T`, and `Fix.W`, which it imports. -/
def walkB : Array (Name × Array UInt64 × Array Name) :=
  #[(`Fix.T, #[(`Fix.t).hash], #[`Fix.W]), (`Fix.W, #[(`Fix.w).hash], #[])]
def factsB (ix? : Option ToolchainIndex) : Facts Id := {
  module := `Fix.R, eligible := .ok ()
  closure := #[{name := `Fix.C, isModuleFile := false, workspace := true}]
  directImports := #[{module := `Fix.T, importAll := some false, workspace := false},
    {module := `Fix.C, importAll := some false, workspace := true}]
  binding := .ok (), modsys := .ok (), closureChangedFast := false, recordedClosure := default
  recordedFlat := false
  recordedClosureParts := none, recordedJoin := none
  usage := .ok (usageOf #[])
  view := fun m => if m == `Fix.C then some impC else none
  viewE := fun _ => none
  kind := fun _ => .toolchain, extraRecorded := fun _ => none, extraOlean := fun _ => true, prefetch := fun _ => pure ()
  importOrder := #[`Fix.T, `Fix.C], resolved := none, modsysKernel := fun ms => ms.map fun _ => some #[]
  toolchainKernel := some walkB
  toolchainIndex? := ix? }
/-- The index after decision A's walk, which skipped `Fix.W`, a module of A's closure (and no workspace module). -/
def ixA : ToolchainIndex := ToolchainIndex.add {} #[(`Fix.T, #[(`Fix.t).hash], #[`Fix.W])] (fun _ => false)
#guard Id.run (kernelDuplicate? (factsB none) (usageOf #[]) #[(`Fix.C, impC)]) ==
  some ({rule := "kernel-duplicate", module? := `Fix.C},
    "Fix.C, whose provides changed, declares a kernel constant that Fix.W declares")
#guard Id.run (kernelDuplicate? (factsB (some ixA)) (usageOf #[]) #[(`Fix.C, impC)]) ==
  Id.run (kernelDuplicate? (factsB none) (usageOf #[]) #[(`Fix.C, impC)])
-- `Fix.T` is not complete in A's index, as its import `Fix.W` was not read; once B's walk joins the index it is
#guard !ixA.complete.contains `Fix.T
def ixAB : ToolchainIndex := ixA.add walkB (fun _ => false)
#guard ixAB.complete.contains `Fix.T && ixAB.complete.contains `Fix.W
-- a module the workspace has is never in the index, so a root that imports it is never complete
#guard !((ToolchainIndex.add {} walkB (· == `Fix.W)).complete.contains `Fix.T)
-- with B's walk in the index, the claim of `Fix.w` still finds `Fix.W`, with the index as without it
#guard Id.run (kernelDuplicate? (factsB (some ixAB)) (usageOf #[]) #[(`Fix.C, impC)]) ==
  Id.run (kernelDuplicate? (factsB none) (usageOf #[]) #[(`Fix.C, impC)])
-- and a claim that no indexed module declares keeps without the walk: the index is used. The facts count the walks.
def impX : UsageImport := {impA with provides := (#[`Fix.x], #[]), providesDigest := d 31}
def counting (f : Facts Id) : Facts (StateM Nat) := {
  module := f.module, eligible := f.eligible, closure := f.closure, directImports := f.directImports
  binding := pure f.binding, modsys := pure f.modsys, closureChangedFast := pure f.closureChangedFast
  recordedClosure := pure f.recordedClosure, recordedFlat := pure f.recordedFlat
  recordedClosureParts := pure f.recordedClosureParts, recordedJoin := pure f.recordedJoin, usage := pure f.usage
  view := fun m => pure (f.view m), viewE := fun m => pure (f.viewE m)
  kind := fun m => pure (f.kind m), extraRecorded := fun m => pure (f.extraRecorded m)
  extraOlean := fun m => pure (f.extraOlean m), prefetch := fun _ => pure (), importOrder := pure f.importOrder
  resolved := pure f.resolved, modsysKernel := fun ms => pure (f.modsysKernel ms)
  toolchainKernel := do modify (· + 1); pure f.toolchainKernel
  toolchainIndex? := f.toolchainIndex?, sealReach? := f.sealReach? }
#guard Id.run ((kernelDuplicate? (counting (factsB (some ixAB))) (usageOf #[]) #[(`Fix.C, impX)]).run 0) == (none, 0)
#guard Id.run ((kernelDuplicate? (counting (factsB none)) (usageOf #[]) #[(`Fix.C, impX)]).run 0) == (none, 1)

-- decision records: Lake's reader takes a record of the current format version, and refuses one of another version and
-- one without a version
def rec (fields : List (String × Json)) : Json :=
  Json.mkObj (fields ++ [("module", ModuleUsage.nameToJson `T.B), ("kind", toJson "terminal")])
#guard (DecisionRecord.ofJson? (DecisionRecord.render `T.B "terminal" [("result", toJson "kept")])) matches .ok _
#guard DecisionRecord.formatVersion == 6
#guard (DecisionRecord.ofJson? (rec [("version", toJson (1 : Nat))])) matches .error _
#guard (DecisionRecord.ofJson? (rec [("version", toJson (5 : Nat))])) matches .error _
#guard (DecisionRecord.ofJson? (rec [])) matches .error _
#guard (DecisionRecord.ofJson? (rec [("version", toJson (6 : Nat))])) matches .ok _

-- a refusal site round-trips with its structured fields (LINUX-4034): the extension, the tree, the query and its stop
-- point, why a read is whole and the key switched off
def siteW : RefusalSite :=
  {rule := "read-states", extension? := `Lean.Meta.simpExtension, cause? := ModuleUsage.WholeCause.notKeyed.name}
#guard (RefusalSite.ofJson? (toJson siteW)).toOption == some siteW
def siteT : RefusalSite :=
  {rule := "read-tree", module? := `Fix.A, extension? := `Lean.Meta.simpExtension,
   tree? := some 1, query? := some 2, stop? := some 0, cause? := some "tree-selection"}
#guard (RefusalSite.ofJson? (toJson siteT)).toOption == some siteT
def siteK : RefusalSite :=
  {rule := "read-tree", extension? := `Lean.Meta.simpExtension, tree? := some 0, cause? := some "key-off",
   key? := some "simp"}
#guard (RefusalSite.ofJson? (toJson siteK)).toOption == some siteK
-- a whole read of an extension that no key covers names its extension and its cause
#guard match decidePure {factsOf #[] .closure with
    usage := .ok {usageOf #[] with readStates := #[(`Lean.Meta.simpExtension, d 40)]}} with
  | .compile s _ => s.rule == "read-states" && s.cause? == some "not-keyed" &&
      s.extension? == some `Lean.Meta.simpExtension
  | .keep => false

-- which part of a used constant changed (LINUX-4034): `Fix.a`'s digest changed; the parts the compile recorded
-- (`usedParts`) against the provider's now (`ownParts`: statement `hi`, unfolding status `lo`) name it
def impA2 : UsageImport :=
  {impA with own := ({} : NameMap _).insert `Fix.a (d 6), ownParts := ({} : NameMap _).insert `Fix.a ⟨1, 2⟩}
def usedSite (was : ModuleUsage.Digest) (bodyReads : Array (Name × Array Name)) : Option RefusalSite :=
  match decidePure {factsOf #[(`Fix.A, #[(`Fix.a, d 5)])] .closure with
      view := fun m => if m == `Fix.A then some impA2 else none
      usage := .ok {usageOf #[(`Fix.A, #[(`Fix.a, d 5)])] with
        usedParts := #[#[was]], usedBodyReads := bodyReads, usedBodyRecorders := #["kernel"]}} with
  | .compile s _ => some s
  | .keep => none
#guard (usedSite ⟨9, 2⟩ #[]).map (·.cause?) == some (some "used-statement")
#guard (usedSite ⟨1, 3⟩ #[]).map (·.cause?) == some (some "used-unfolding")
-- the pair: a body-only change of a constant whose body a recorder saw the module read, and of one with no read shown,
-- which names the recorders that were on (not yet the bodies key's unread read: only the kernel's recorder is on)
#guard (usedSite ⟨1, 2⟩ #[(`Fix.A, #[`Fix.a])]).map (fun s => (s.cause?, s.recorders?, s.declaration?)) ==
  some (some "used-body-read", none, some `Fix.a)
#guard (usedSite ⟨1, 2⟩ #[]).map (fun s => (s.cause?, s.recorders?, s.declaration?)) ==
  some (some "used-body", some "kernel", some `Fix.a)

-- which part of the closure changed (LINUX-4034): `Fix.A`'s closure parts now against the parts the compile recorded,
-- which the key gives folded (`recordedClosureParts`, `foldClosureParts`); the module's `.usage` is not read, so these
-- facts give none. One table part changed (the unification hints, `tableParts[6]`): `closure-tables`, naming that table
-- alone; the order alone: `closure-order`, naming none
def partsNow : Array ModuleUsage.Digest := ModuleUsage.tableParts.mapIdx fun k _ => d (60 + k)
def unreadUsage : Except Refusal UsageSidecar :=
  .error ({rule := "replay-unread", check? := some "usage"}, "a closure-changed decision read the .usage")
def recordedA (recorded : ModuleUsage.Digest × Array ModuleUsage.Digest) :
    Option (ModuleUsage.Digest × Array ModuleUsage.Digest) :=
  foldClosureParts #[`Fix.A] fun m => if m == `Fix.A then some recorded else none
def closureSite (recorded : ModuleUsage.Digest × Array ModuleUsage.Digest) : Option RefusalSite :=
  match decidePure {factsOf #[] .closure with
      view := fun m => if m == `Fix.A then some {impA with closureParts? := some (d 50, partsNow)} else none
      recordedClosure := d 99, recordedClosureParts := recordedA recorded, usage := unreadUsage, keysOff := joinOff} with
  | .compile s _ => some s
  | .keep => none
#guard (closureSite (d 50, partsNow.set! 6 (d 99))).map (fun s => (s.rule, s.cause?, s.tables?)) ==
  some ("closure-changed", some "closure-tables", some "Lean.Meta.unificationHintExtension")
#guard (closureSite (d 51, partsNow)).map (fun s => (s.cause?, s.tables?)) == some (some "closure-order", none)
-- the derived constants of another module's base are a part of their own, apart from every table: a change there alone
-- is `closure-derived`, naming `derivedConsts`; with a table, `closure-tables`, naming both
#guard (closureSite (d 50, partsNow.set! 9 (d 98))).map (fun s => (s.cause?, s.tables?)) ==
  some (some "closure-derived", some "derivedConsts")
#guard (closureSite (d 50, (partsNow.set! 9 (d 98)).set! 1 (d 97))).map (fun s => (s.cause?, s.tables?)) ==
  some (some "closure-tables", some "Lean.Meta.instanceExtension,derivedConsts")
#guard (closureSite (d 51, partsNow.set! 6 (d 99))).map (fun s => (s.cause?, s.tables?)) ==
  some (some "closure-both", some "Lean.Meta.unificationHintExtension")
-- a direct import whose current record holds no parts: what changed cannot be told, `uncomputed` (never `closure-both`)
#guard (match decidePure {factsOf #[] .closure with
      view := fun m => if m == `Fix.A then some impA else none
      recordedClosure := d 99, recordedClosureParts := recordedA (d 51, partsNow), usage := unreadUsage,
      keysOff := joinOff} with
    | .compile s _ => (s.cause?, s.tables?)
    | .keep => (some "keep", none)) == (some "uncomputed", none)
-- a key that records no parts: `uncomputed`, whatever the current parts
#guard (match decidePure {factsOf #[] .closure with
      view := fun m => if m == `Fix.A then some {impA with closureParts? := some (d 50, partsNow)} else none
      recordedClosure := d 99, recordedClosureParts := none, usage := unreadUsage, keysOff := joinOff} with
    | .compile s _ => (s.cause?, s.tables?)
    | .keep => (some "keep", none)) == (some "uncomputed", none)
-- the closure shortcut's path (`closureChangedFast`) names the part as the slow path does
#guard (match decidePure {factsOf #[] .closure with
      view := fun m => if m == `Fix.A then some {impA with closureParts? := some (d 50, partsNow)} else none
      closureChangedFast := true, recordedClosureParts := recordedA (d 50, partsNow.set! 9 (d 98))
      usage := unreadUsage, keysOff := joinOff} with
    | .compile s _ => (s.rule, s.cause?, s.tables?)
    | .keep => ("keep", none, none)) == ("closure-changed", some "closure-derived", some "derivedConsts")
-- the fold tells parts apart by module: the same digests under another module's name are another fold
#guard foldClosureParts #[`Fix.A] (fun _ => some (d 50, partsNow)) !=
  foldClosureParts #[`Fix.B] (fun _ => some (d 50, partsNow))
#guard foldClosureParts #[`Fix.A] (fun _ => some (d 50, #[d 1])) == none

-- a read of a tree by key (LINUX-4034): `Fix.A` exports one entry of trie 0 of `x`, which the recorded query
-- selects, and the record's parts are those of that entry with digest `d 30`
def treeEntry (dg : ModuleUsage.Digest) : ModuleUsage.TreeEntry :=
  { bucket := 0x701, path := #[0x701, 0x800], names := #[], digest := dg }
def treeQs : ModuleUsage.TreeQueries := { trees := #[{ ext := `x, trie := 0, «strict» := #[#[0x701, 0x800]] }] }
def treeImp (dg : ModuleUsage.Digest) : UsageImport :=
  {impA with extMods := #[(`x, dg)], extTrees := #[{ ext := `x, kind := .strict, entries := #[treeEntry dg] }]}
def treeRow : ModuleUsage.TreeRead :=
  let p := ModuleUsage.treeReadParts (treeQs.indexFor `x) `x .strict 0
    #[(`Fix.A, (treeImp (d 30)).toOwnReadDigests.toImportReadDigests)] #[]
  { ext := `x, kind := .strict, trie := 0, whole := d 99, selection := p.selection, fixed := #[],
    selected := p.selected, selParts := ModuleUsage.treePartsHex p.selParts,
    visitParts := ModuleUsage.treePartsHex p.visitParts }
def treeSite (now : ModuleUsage.Digest) : Option (Option Name × Option String × Option Nat) :=
  match decidePure {factsOf #[] .closure with
      view := fun m => if m == `Fix.A then some (treeImp now) else none
      usage := .ok {usageOf #[] with readTrees := #[treeRow], treeQueries := treeQs}} with
  | .compile s _ => some (s.module?, s.cause?, s.query?)
  | .keep => none
-- control: the entry unchanged keeps the module
#guard treeSite (d 30) == none
-- the entry's digest changed: its module, the selection part and the query that selects it
#guard treeSite (d 31) == some (some `Fix.A, some "tree-selection", some 0)
-- the entry's digest is now unvouched, which never keeps the read: its module, with a cause of its own
#guard treeSite ModuleUsage.unvouchedDigest == some (some `Fix.A, some "tree-unvouched", some 0)

-- a read of a `module` file's exported view names its extension, as the read of the private view does
def exportedSite (u : UsageSidecar) : Option (String × Option String × Option Name) :=
  match decidePure {factsOf #[] .closure with
      viewE := fun m => if m == `Fix.A then
        some {impA with extDecls := #[(`x, `Fix.a, d 41)], extMods := #[(`x, d 41)]} else none
      usage := .ok u} with
  | .compile s _ => some (s.rule, s.check?, s.extension?)
  | .keep => none
#guard exportedSite {usageOf #[] with readDeclsE := #[(`x, `Fix.A, `Fix.a, d 40)]} ==
  some ("read-decl-entry", some "exported", some `x)
#guard exportedSite {usageOf #[] with readModulesE := #[(`x, `Fix.A, d 40)]} ==
  some ("read-module-entries", some "exported", some `x)
