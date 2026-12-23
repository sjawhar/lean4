/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.UsageCutoff
import all Lake.Build.UsageCutoff
public import Lean.Util.ModuleUsage
import Lake.Config.Monad

/-!
# The usage cutoff's verdict, over facts

`Lake.UsageDecide.decide` decides whether a stale module may keep its last compile's outputs, from the facts its
records and its closure's records give (`Facts`), and reads nothing else: no file, no environment. Lake's build and the
merge-queue gate's `usage_verdict` are its two callers. Each gathers the facts its own way and gives them to `decide`,
so both apply one rule, with one set of reasons (LINUX-2693; the design is dispatch://LINUX-2693/artifact/usage-decide-api-md).

The facts are accessors in a monad `m`, so that a caller can keep its early exits and lazy reads: Lake checks the
closure before it parses a `.usage`, reads a `.resolved` only when a provider changed, and walks the toolchain only
when a constant is claimed. A caller with every fact at hand takes `m := Id` (`decidePure`). `decide`'s result does not
depend on the order in which it calls the accessors, given accessors that answer the same each time.

Three facts are each caller's own checks, because the two callers hash files differently (Lake: `contentHash` of the
bytes; the gate: the `sha256` digests of its digests files): `binding` (the records are this module's, under this
build's inputs, and bind the outputs a keep would take), `modsys` (the closure's module-system files have the bytes the
compile read) and `extraOlean` (an `extra` module's `.olean` has the bytes the compile read). `decide` takes only their
outcome, and the shared case table (`tests/lake/tests/usageDecide`) has a row on which each must refuse.

Every refusal carries a structured site (`RefusalSite`): the rule, the caller check when one refused, and the module and
artifact it concerns.
-/

open System Lean

namespace Lake.UsageDecide

/-- Where a refusal comes from: the rule that refused (a stable id, `RefusalSite.rule`), the caller check when one of the
caller's own checks refused (`binding`, `modsys`, `usage`, `extraOlean`, `eligible`), the module (the provider of what
changed) and the artifact it concerns, when there is one; for a read of an extension, the extension, the tree of
an indexed extension, the query that selected or visited what changed (its number in the record's queries of that
tree, `Lean.ModuleUsage.treeQuerySelecting`) and its stop point (its position in the query's key codes), and for a
read the record keeps whole, why (`Lean.ModuleUsage.WholeCause.name`), with the key switched off when that is why
(`Lean.ModuleUsage.UsageKey.name`); for a read of a tree by key, the part of its digest that changed (`tree-selection`
or `tree-visited`, as its cause, or `tree-unvouched`); for an extra module, the kind of use (`machinery`,
`declaration`, `indirect`, `compiler-code`, or `declarations` for several) and the one declaration whose data it was
used for; for a whole read of the name map or of a header, the syntax kinds of the constructs that made it (sorted,
each a name component array, as a kind can hold a comma: machcsl's `path_inventory%` is
`Firmware.Draft.PathInventory.«termPath_inventory%_[_,,]»`);
for a used constant whose body alone changed with no read of it shown (`used-body`), the body-read recorders that were
on (comma-separated; empty when none was); and for a changed closure, the table parts that changed
(`Lean.ModuleUsage.tableParts`, comma-separated). A harness groups decisions by these fields, never by the reason's
text. -/
public structure RefusalSite where
  rule : String
  check? : Option String := none
  module? : Option Name := none
  artifact? : Option String := none
  extension? : Option Name := none
  tree? : Option Nat := none
  query? : Option Nat := none
  stop? : Option Nat := none
  cause? : Option String := none
  key? : Option String := none
  useKind? : Option String := none
  declaration? : Option Name := none
  construct? : Option (Array Name) := none
  recorders? : Option String := none
  tables? : Option String := none
  deriving Inhabited, BEq, Repr

/-- A refusal site as JSON; its module, extension and declaration are name component arrays
(`Lean.ModuleUsage.nameToJson`), as every name of the usage cutoff's protocol is. -/
public instance : ToJson RefusalSite where
  toJson s :=
    let name (n? : Option Name) : Json := match n? with | some n => ModuleUsage.nameToJson n | none => .null
    Json.mkObj [
      ("rule", toJson s.rule),
      ("check", toJson s.check?),
      ("module", name s.module?),
      ("artifact", toJson s.artifact?),
      ("extension", name s.extension?),
      ("tree", toJson s.tree?),
      ("query", toJson s.query?),
      ("stop", toJson s.stop?),
      ("cause", toJson s.cause?),
      ("key", toJson s.key?),
      ("useKind", toJson s.useKind?),
      ("declaration", name s.declaration?),
      ("construct", match s.construct? with
        | some ks => Json.arr (ks.map ModuleUsage.nameToJson)
        | none => .null),
      ("recorders", toJson s.recorders?),
      ("tables", toJson s.tables?)]

/-- Parses a refusal site as `ToJson RefusalSite` writes it. -/
public def RefusalSite.ofJson? (j : Json) : Except String RefusalSite := do
  let name? (field : String) : Except String (Option Name) := match j.getObjValD field with
    | .null => pure none
    | m => do let n ← fromJson? (α := SidecarName) m; pure (some n.name)
  return {
    rule := ← j.getObjValAs? String "rule"
    check? := ← j.getObjValAs? (Option String) "check"
    module? := ← name? "module"
    artifact? := ← j.getObjValAs? (Option String) "artifact"
    extension? := ← name? "extension"
    tree? := ← j.getObjValAs? (Option Nat) "tree"
    query? := ← j.getObjValAs? (Option Nat) "query"
    stop? := ← j.getObjValAs? (Option Nat) "stop"
    cause? := ← j.getObjValAs? (Option String) "cause"
    key? := ← j.getObjValAs? (Option String) "key"
    useKind? := ← j.getObjValAs? (Option String) "useKind"
    declaration? := ← name? "declaration"
    construct? := ← match j.getObjValD "construct" with
      | .null => pure none
      | c => do
        let ks ← fromJson? (α := Array SidecarName) c
        pure (some (ks.map (·.name)))
    recorders? := ← j.getObjValAs? (Option String) "recorders"
    tables? := ← j.getObjValAs? (Option String) "tables"
  }

/-- The kind of use and the one declaration of the extra uses of `mm` a usage record names (`extraUses`): `machinery`
if any use is of the module itself (or of compiler code), else the kind and the declaration when every use is for one
declaration's data, else `declarations`. -/
public def extraUseOf (uses : Array (Name × String × Name)) (mm : Name) : Option String × Option Name :=
  let mine := uses.filter (·.1 == mm)
  if mine.isEmpty then (none, none)
  else if mine.any fun (_, k, _) => k == "machinery" || k == "compiler-code" then
    (some (if mine.any (·.2.1 == "machinery") then "machinery" else "compiler-code"), none)
  else
    let decls := (mine.map (·.2.2)).qsort Name.quickLt |>.eraseReps
    if h : decls.size = 1 then
      (some (if mine.any (·.2.1 == "declaration") then "declaration" else "indirect"), some decls[0])
    else (some "declarations", none)

/-- The syntax kinds of the constructs that made a whole read (`wholeConstructs`) of kind `read` (and of module `mm`
for a header), sorted by their component strings in order, or none if the record names none. -/
public def constructsOf (rows : Array (String × Option Name × Name)) (read : String) (mm? : Option Name := none) :
    Option (Array Name) :=
  let comps (n : Name) : List String := n.components.map fun
    | .str _ s => s
    | .num _ k => toString k
    | .anonymous => ""
  let ks := (rows.filter fun (r, m?, _) => r == read && m? == mm?).map (·.2.2)
  if ks.isEmpty then none else some (ks.qsort fun a b => decide (comps a < comps b))

/-- The instance table's extension (`Lean.Meta.instanceExtension`), which a refusal of a read of instances names. -/
public def instanceExtensionName : Name := `Lean.Meta.instanceExtension

/-- The site of a refusal by the selection of trie `r.trie` of `r.ext`, and a note for its reason (LINUX-4034), found
only once that digest differs: the part that changed (`tree-selection` where the selected entries' digest differs,
else `tree-visited`, the visited nodes), the first module of `closure`, in its order, whose part of the digest differs
from the record's (`Lean.ModuleUsage.treeReadParts`), and the first recorded query of the trie that selects that
module's current entries (`tree-selection`) or whose walk visits them (`tree-visited`), with its stop point. Where the
selected entries' digest is unvouched, now or in the record, which never keeps the read, the cause is `tree-unvouched`
and the module the first whose selected entries are unvouched (now's, else the record's, whose kept bits are then all
set). The note names the module, and says so when no module's part differs (or none is unvouched) or when no
recorded query selects or visits the module's current entries (an entry removed, or selected by its names alone). -/
public def treeChangeSite (queries : ModuleUsage.TreeQueries) (r : ModuleUsage.TreeRead)
    (idx : ModuleUsage.TreeQueryIndex) (closure : Array (Name × ModuleUsage.ImportReadDigests)) :
    RefusalSite × String :=
  let now := ModuleUsage.treeReadParts idx r.ext r.kind r.trie closure r.fixed
  let unvouched := now.selected == ModuleUsage.unvouchedDigest || r.selected == ModuleUsage.unvouchedDigest
  let selection := unvouched || now.selected != r.selected
  let site : RefusalSite :=
    {rule := "read-tree", extension? := r.ext, tree? := some r.trie.toNat,
     cause? := some (if unvouched then "tree-unvouched" else if selection then "tree-selection" else "tree-visited")}
  let was := (ModuleUsage.treePartsOfHex (if selection then r.selParts else r.visitParts)).getD #[]
  let first? := if unvouched then now.unvouched? <|> (was.find? (·.2 == ModuleUsage.treePartMask)).map (·.1)
    else ModuleUsage.treePartsFirstChange was (if selection then now.selParts else now.visitParts)
  match first?.bind fun i => closure[i]? with
  | none =>
    (site, if unvouched then ", and no module's selected entries are unvouched"
      else ", and no module's part of them differs")
  | some (mm, d) =>
    let site := {site with module? := some mm}
    let entries := (d.extTrees.find? (·.ext == r.ext)).map (·.entries) |>.getD #[]
    let q? := (queries.trees.find? fun s => s.ext == r.ext && s.trie == r.trie).bind fun s =>
      if selection then ModuleUsage.treeQuerySelecting s r.kind entries
      else ModuleUsage.treeQueryVisiting s entries r.fixed
    let inMM := if unvouched then s!", in {mm}, whose selected entries are unvouched" else s!", in {mm}"
    match q? with
    | some (q, stop) => ({site with query? := some q, stop? := some stop}, inMM)
    | none => (site, s!"{inMM}, and no recorded query {if selection then "selects" else "visits"} its entries now")

public instance : FromJson RefusalSite := ⟨RefusalSite.ofJson?⟩

/-- A verdict: keep the last compile's outputs, or compile, with the site and the reason of the first refusal. -/
public inductive Decision where
  | keep
  | compile (site : RefusalSite) (reason : String)
  deriving Inhabited, BEq, Repr

/-- What a name that a record mentions is, to the build. -/
public inductive ModuleKind where
  /-- A workspace module of the decided module's import closure. -/
  | closure
  /-- A module the build does not compile (a toolchain module), pinned by the toolchain's githash; also a module of the
  closure that is not a workspace module. -/
  | toolchain
  /-- A workspace module that is not in the decided module's import closure: an import edge to it was removed. -/
  | otherWorkspace
  /-- Neither, as far as the caller can tell. -/
  | unknown
  deriving Inhabited, BEq, Repr

/-- A module of the decided module's import closure, as the build's setup gives it. -/
public structure ClosureModule where
  name : Name
  /-- A module-system file: the parts of it that the key pins are the caller's `modsys` check (`UsekeySidecar.pins`), and
  its other records are its key's views (`ClosureModule.level`, `Facts.view`, `Facts.viewE`). -/
  isModuleFile : Bool
  /-- A module the build compiles (Lake: `findModule?`). -/
  workspace : Bool
  /-- For a workspace module, its header's imports, in header order (`sealBreach?` walks them); none for another. -/
  imports : Array Edge := #[]
  /-- The level at which the decided module loads it (`ImportView.of` its artifacts): a non-module file's, a module-system
  file's exported level, or its private part too (`import all`, or a non-module importer). -/
  level : ImportView := .plain
  deriving Inhabited, Repr

/-- A refusal of one of the caller's own checks, with its site and reason. -/
public abbrev Refusal := RefusalSite × String

/-- The facts a verdict reads. The caller gathers them, from files or from memory; `decide` reads nothing else. -/
public structure Facts (m : Type → Type) where
  /-- The decided module. -/
  module : Name
  /-- Whether the module may be kept at all (`usageEligible`). -/
  eligible : Except Refusal Unit
  /-- The decided module's header imports, in header order. -/
  directImports : Array Edge
  /-- The modules of the import closure, sorted by `Name.quickLt`, each once, each workspace module with its header's
  imports (`ClosureModule.imports`). -/
  closure : Array ClosureModule
  /-- Whether the decided module is a module-system file (`flatClosure`). -/
  isModule : Bool := false
  /-- The caller's check that the last compile's records are this module's, under this build's inputs, and bind the
  outputs a keep would take. -/
  binding : m (Except Refusal Unit)
  /-- The caller's check that the closure's module-system files have the bytes the last compile read. -/
  modsys : m (Except Refusal Unit)
  /-- A shortcut the caller may take to show that a direct import's closure changed (`true`); `false` if it takes none.
  The fold of the closures (`recordedClosure`) shows the same, later. -/
  closureChangedFast : m Bool
  /-- The fold of the direct imports' closures as the last compile imported them (Lake: the `.usekey`'s `closure`). -/
  recordedClosure : m ModuleUsage.Digest
  /-- Whether the last compile's closure was checked row by row (`flatClosure`; Lake: the `.usekey`'s `flat`). -/
  recordedFlat : m Bool
  /-- The fold of the direct imports' closure parts as the last compile imported them (`foldClosureParts`; Lake: the
  `.usekey`'s `directClosureParts`), or `none` if its records do not give them, so that a `closure-changed` decision
  names which part changed without reading the module's `.usage` (LINUX-4034). -/
  recordedClosureParts : m (Option (ModuleUsage.Digest × Array ModuleUsage.Digest))
  /-- The closure join's record of the last compile (`JoinRecord`; Lake: the `.usekey`'s `join`), or `none` if its
  records give none: what a decision whose closure changed checks that no `.usage` records (LINUX-4034). -/
  recordedJoin : m (Option JoinRecord)
  /-- The last compile's `.usage`, the one the binding names, or the caller's refusal. -/
  usage : m (Except Refusal UsageSidecar)
  /-- The current record of a module of the closure, bound to its current outputs (Lake: `importUsage?`), or `none`
  if there is none that binds. -/
  view : Name → m (Option UsageImport)
  /-- The current exported view of a module-system file of the closure, bound to its current `.olean` (Lake:
  `importUsageE?`), or `none`: what a compile that loaded it with `import all` read in its public scope
  (`UsageSidecar.usedE` and the other reads of that view). -/
  viewE : Name → m (Option UsageImport)
  /-- What a name that a record mentions is (`ModuleKind`). -/
  kind : Name → m ModuleKind
  /-- The `moduleDigest` of a workspace `extra` module as the last compile's records bind it (Lake: the `.usekey`'s
  `extra`), or `none` if they do not record the module. -/
  extraRecorded : Name → m (Option ModuleUsage.Digest)
  /-- The caller's check that a workspace `extra` module's `.olean` has the bytes the last compile read. -/
  extraOlean : Name → m Bool
  /-- A hint that `decide` will read the views of these modules next, which the caller may read together. -/
  prefetch : Array Name → m Unit
  /-- The modules of the closure in Lean's import order (`importModulesCore`: each module after its imports, at its
  first discovery). -/
  importOrder : m (Array Name)
  /-- The `.resolved` table whose bytes have the `.usage`'s `resolvedDigest`, or `none`. -/
  resolved : m (Option ModuleUsage.ResolvedTable)
  /-- The kernel constants, as `Name.hash`, of each module-system file of `mods` (modules of the closure), in the order
  of `mods`: those of the parts of its `.olean` that the decided module loads (its `.olean` alone at the exported level,
  every part at the private level), or `none` for one whose constants cannot be read (Lake: a part cannot be read or no
  longer has the bytes the decision hashed, or Lake's Lean is not the toolchain's, whose data layout the read assumes;
  `Lake.modsysKernels`). -/
  modsysKernel : Array Name → m (Array (Option (Array UInt64)))
  /-- Each toolchain module that a fresh compile of the module imports, with its kernel constants as `Name.hash` and the
  modules its `.olean` imports: the modules its direct imports and the workspace modules of its closure name outside
  the workspace, and their imports, transitively, as a non-module file imports every module its imports reach, except
  the modules of the closure; `none` if one cannot be found or read (Lake: also if Lake's Lean is not the toolchain's;
  `Lake.toolchainKernel`). The imports serve the toolchain index (`ToolchainIndex.add`), not the rule. -/
  toolchainKernel : m (Option (Array (Name × Array UInt64 × Array Name)))
  /-- The caller's toolchain index (`ToolchainIndex`), if it keeps one: memoization only, built by `ToolchainIndex.add`
  from the answers of `toolchainKernel`. With it, `kernelDuplicate?` asks no `toolchainKernel` when every toolchain
  module the headers name (`Facts.toolchainRoots`) is complete in it and no claimed constant is in it; the decision is
  the one without it. -/
  toolchainIndex? : Option ToolchainIndex := none
  /-- The caller's seal reach map (`SealReach`), if it keeps one: memoization only, built by `sealReachOf`; the decision
  is the one without it (`sealBreach?`). -/
  sealReach? : Option SealReach := none
  /-- The finer usage keys to read whole (LINUX-4034): each record of such a key is decided by the whole digest it keeps
  beside its keyed one, as the release before the key decided it. `decide` adds the default set (`defaultOff`); Lake
  fills this from `LAKE_USAGE_KEYS_OFF`, the gate from its own setting. -/
  keysOff : Array ModuleUsage.UsageKey := #[]
  /-- The release's default set of keys read whole (`Lean.ModuleUsage.UsageKey.releaseDefaultOff`), which `decide` reads
  whole beside `keysOff`, with the cause `default-off`. Lake fills it from `usageKeysDefaultOff`, where a test adds
  keys. -/
  defaultOff : Array ModuleUsage.UsageKey := ModuleUsage.UsageKey.releaseDefaultOff

/-- The decided module's direct imports that are workspace modules (`directModulesOf`). -/
public def Facts.directModules (f : Facts m) : Array Name :=
  directModulesOf f.directImports

/-- Whether the closure join decides a changed closure (LINUX-4034): no key read whole names `closure-join`
(`Facts.keysOff`, `Facts.defaultOff`). -/
public def Facts.closureJoin (f : Facts m) : Bool :=
  !(f.keysOff ++ f.defaultOff).any (·.name == ModuleUsage.UsageKey.closureJoin.name)

/-- The toolchain modules that the headers `directImports` (of the decided module) and those of the closure's
workspace modules name, outside the closure (`closure`): the roots of the walk `Facts.toolchainKernel` answers for,
each once, sorted by `Name.quickLt`, as the closure join records them (`JoinRecord.roots`). -/
public def toolchainRootsOf (directImports : Array Edge) (closure : Array ClosureModule) : Array Name :=
  let inClosure : NameSet := closure.foldl (fun s c => s.insert c.name) {}
  (directImports ++ closure.flatMap (fun c => if c.workspace then c.imports else #[]))
    |>.filter (fun e => !e.workspace && !inClosure.contains e.module) |>.map (·.module)
    |>.qsort Name.quickLt |>.eraseReps

/-- The toolchain modules that the headers of the decided module and of its closure's workspace modules name, outside
the closure: the roots of the walk `Facts.toolchainKernel` answers for (`toolchainRootsOf`). -/
public def Facts.toolchainRoots (f : Facts m) : Array Name :=
  toolchainRootsOf f.directImports f.closure

/-- The cross-module compiler tables of a closure as the closure join compares them (LINUX-4034, `JoinRecord.tables`):
`rows`, the closure's workspace modules in import order with their records, each module whose `table` is not the one
of its derived constants alone (`UsageImport.derivedOnlyTable`) with its `table`, in that order. Only the order of
those modules counts, so a module that adds to no table can join, leave or move without changing it; a module whose
tables hold only derived constants of another module's base is checked by name instead (`resolvedChanges?`), as the
compiler finds them by name. -/
public def joinTables (rows : Array (Name × UsageImport)) : ModuleUsage.Digest :=
  let contrib := rows.filter fun (_, imp) => imp.table != imp.derivedOnlyTable.get
  (({} : ModuleUsage.Enc).array contrib fun e (n, imp) => e.name n |>.digest imp.table).finish

/--
`ix` with the modules of `reached`, an answer of `Facts.toolchainKernel` (a walk's modules, each with its kernel
constants as `Name.hash` and the modules its `.olean` imports), except those that `workspace` says the caller's
workspace has (whose `.olean` a later build step can replace), and with every module complete whose every import,
transitively, is now in the index. A walk skips the modules of its decision's closure, so an answer alone does not show
that a module's imports were read: completeness is taken from the imports the index holds, never from the answer. A
module the index holds already is skipped.
-/
public def ToolchainIndex.add (ix : ToolchainIndex) (reached : Array (Name × Array UInt64 × Array Name))
    (workspace : Name → Bool) : ToolchainIndex := Id.run do
  let mut ix := ix
  for (m, hs, imps) in reached do
    if workspace m || ix.imports.contains m then continue
    ix := { ix with
      imports := ix.imports.insert m imps
      declarers := hs.foldl (init := ix.declarers) fun d h => d.insert h (((d.find? h).getD #[]).push m) }
  -- complete: in the index, and every import complete; `fuel` bounds the depth (imports have no cycle)
  let rec isComplete (fuel : Nat) (done : NameSet) (m : Name) : Bool × NameSet :=
    match fuel with
    | 0 => (false, done)
    | fuel + 1 =>
      if done.contains m then (true, done) else
      match ix.imports.find? m with
      | none => (false, done)
      | some imps =>
        let (ok, done) := imps.foldl (init := (true, done)) fun (ok, done) i =>
          if ok then isComplete fuel done i else (false, done)
        (ok, if ok then done.insert m else done)
  let fuel := ix.imports.foldl (init := 1) fun n _ _ => n + 1
  let mut done := ix.complete
  for (m, _, _) in reached do
    done := (isComplete fuel done m).2
  return { ix with complete := done }

/--
The seal walk of `sealBreach?` (`sealBreach?`'s doc), from `memo`: `memo` with, for the decided module and each
workspace module of its closure, and each module the walk visits from them, the sealed module it reaches through
`import all` alone and whether every edge of the path had its flag. A module `memo` holds is not walked again, so a caller that keeps
the map across decisions (`Facts.sealReach?`) walks each module once while the headers stay the same.
-/
public def sealReachOf (f : Facts m) (memo : SealReach := {}) : SealReach := Id.run do
  let headers : NameMap (Array Edge) :=
    f.closure.foldl (init := ({} : NameMap (Array Edge)).insert f.module f.directImports) fun hs cm =>
      if cm.workspace then hs.insert cm.name cm.imports else hs
  -- the sealed module that `x` reaches through `import all` alone, and whether every edge of the path had its flag,
  -- memoized in `memo`; `fuel` bounds the depth
  let rec unsealedBy (fuel : Nat) (memo : NameMap (Option (Name × Bool))) (x : Name) :
      Option (Name × Bool) × NameMap (Option (Name × Bool)) :=
    match fuel with
    | 0 => (some (x, true), memo)
    | fuel + 1 =>
      match memo.find? x with
      | some r => (r, memo)
      | none =>
        let (r, memo) := ((headers.find? x).getD #[]).foldl (init := (none, memo)) fun (r, memo) e =>
          if r.isSome || e.importAll == some false then (r, memo)
          else if Lean.sealedDataModules.contains e.module then (some (e.module, e.importAll.isSome), memo)
          else if e.workspace then
            let (r, memo) := unsealedBy fuel memo e.module
            (r.map fun (s, known) => (s, known && e.importAll.isSome), memo)
          else (none, memo)
        (r, memo.insert x r)
  let fuel := f.closure.size + 2
  let mut memo := memo
  for x in #[f.module] ++ (f.closure.filter (·.workspace)).map (·.name) do
    memo := (unsealedBy fuel memo x).2
  return memo

/--
The first module, of the decided module (its header, `Facts.directImports`) and then the workspace modules of its
closure in order (`ClosureModule.imports`), that reaches a sealed toolchain module (`Lean.sealedDataModules`) through
`import all` alone, with that sealed module and whether every edge of the path had its flag (`Edge.importAll`): its
header `import all`s one, or `import all`s a workspace module that reaches one. Such a module's private part can read
imported data past the seal without a record, and so can the code it exposes to its importers; so can code of any
module of the closure, which runs inlined in the decided module's compile however that module reaches it. The walk
reads only the edges the caller gives, and follows an edge whose flag the caller does not know as an `import all`, so
it fails closed. A walk deeper than the closure (an import cycle, which Lean refuses) counts as reaching the module it
stopped at.
-/
public def sealBreach? (f : Facts m) : Option (Name × Name × Bool) := Id.run do
  let memo := sealReachOf f (f.sealReach?.getD {})
  for x in #[f.module] ++ (f.closure.filter (·.workspace)).map (·.name) do
    if let some (some (s, known)) := memo.find? x then return some (x, s, known)
  return none

/-- Whether a module may be kept by the usage cutoff at all: not precompiled. -/
public def usageEligible (module : Name) (shouldPrecompile : Bool) : Except Refusal Unit :=
  if shouldPrecompile then
    .error ({rule := "ineligible", check? := "eligible", module? := module, artifact? := "precompiled"},
      "it is precompiled, which the usage cutoff does not keep")
  else .ok ()

/-- At most three of `names`, for a reason. -/
public def sealedReadsText (names : Array Name) : String :=
  ", ".intercalate (names.extract 0 3 |>.map toString).toList ++ (if names.size > 3 then ", ..." else "")

/--
Why an importer of a workspace module may run code that read imported data past the seal, from `imp?`, the record of
that module which the importer's decision binds: the record names a reader past the seal (`UsageImport.sealedReads`),
does not list every read (`sealedReadsComplete` false; its compile's recorder heap was not reserved, which the record
names, `UsageImport.recorderHeapFailure`), or there is none, so nothing shows that it read none, and the importer fails
closed. A record marked `noskip` for a heartbeat exhaustion, or for digests it could not compute, still lists every
name the compile read.
-/
public def sealedReadsReason? (imp? : Option UsageImport) : Option String :=
  let unshown := "so nothing shows that it read no imported data past the seal"
  match imp? with
  | none => some s!"has no current usage record, {unshown}"
  | some imp =>
    if let some why := imp.recorderHeapFailure then some s!"has an incomplete usage record ({why}), {unshown}"
    else if !imp.sealedReads.isEmpty then some s!"read imported data past the seal ({sealedReadsText imp.sealedReads})"
    else if !imp.sealedReadsComplete then some s!"has a usage record that may miss a read, {unshown}"
    else none

/-- Whether the closure is checked row by row (the `.usage`'s `closureFlat`) instead of composed from the direct
imports' recorded closures (`currentClosure`, `edgesCurrent`): for a module-system file, when its closure holds one;
for another module, when a direct import is one (Lake's `flatClosure`). -/
public def flatClosure (f : Facts m) : Bool :=
  if f.isModule then f.closure.any (·.isModuleFile)
  else
    let files : NameSet := f.closure.foldl (fun s c => if c.isModuleFile then s.insert c.name else s) {}
    f.directImports.any fun e => files.contains e.module

/-- The modules of the closure the compile loaded with data, from the `.usage`'s `closureFlat` rows, for a closure
checked row by row (`flat`) with rows; `none` otherwise (every module counts). One loaded for its IR only is pinned
whole (`UsageSidecar.pins`), and one without a row was not loaded. -/
public def loadedWithData? (usage : UsageSidecar) (flat : Bool) : Option NameSet :=
  if flat then usage.loadedWithData? else none

/-- The first module of the closure that the compile loaded with data (`loadedWithData?`) but that carried no digests
when Lean compiled the module (`UsageSidecar.digested`, sorted as `closure` is by `Name.quickLt`), or `none`. The
modules `joined`, which the closure join found joined the closure since (`joinSets`), are not asked. -/
public def uncoveredModule? (usage : UsageSidecar) (closure : Array ClosureModule) (flat : Bool)
    (joined : NameSet := {}) : Option Name := Id.run do
  let ds := usage.digested
  let loaded? := loadedWithData? usage flat
  let mut i := 0
  for cm in closure do
    if joined.contains cm.name then continue
    if let some loaded := loaded? then
      unless loaded.contains cm.name do continue
    while h : i < ds.size do
      if Name.quickLt ds[i].1 cm.name then i := i + 1 else break
    unless ds[i]?.any (·.1 == cm.name) do return some cm.name
  return none

/-- The reason for a closure that is not the one the last compile imported: a direct import's closure changed, or a
direct import has no record that shows its closure (`decide`'s one closure site, `closure-changed`). -/
def closureChanged : String :=
  "its import closure changed, or a direct import has no usage record that shows its closure, so a name it looked up, \
    used or referred to may resolve elsewhere"

variable {m : Type → Type} [Monad m]

/-- The fold of the direct imports' current closures, with their names, as Lake's `.usekey` records it: `none` if one
has no current record. -/
public def currentClosure (f : Facts m) : m (Option ModuleUsage.Digest) := do
  let mods := f.directModules
  let mut e := ({} : ModuleUsage.Enc).nat mods.size
  for mm in mods do
    let some imp ← f.view mm | return none
    e := e.name mm |>.digest imp.closure
  return some e.finish

/-- Whether every edge of the closure is current: for every module `x` of the closure and every direct import `y` of `x`
that `x`'s record lists with a closure, `y` is a module of the closure whose current `closure` is the one `x`'s compile
imported. Only a closure that is composed (not `flatClosure`) is checked this way. -/
public def edgesCurrent (f : Facts m) : m Bool := do
  let names : NameSet := f.closure.foldl (·.insert ·.name) {}
  for cm in f.closure do
    let some imp ← f.view cm.name | return false
    for (y, recorded) in imp.importedClosures do
      unless names.contains y do continue
      let some cur ← f.view y | return false
      unless cur.closure == recorded do return false
  return true

/--
The first way, as a compile reason, in which the closure the compile loaded (the `.usage`'s `closureFlat` rows) is not
the one a compile now loads with the same compiler tables (`none` if it is that one): each workspace module the compile
loaded with data is still in the closure, at the level it loaded it (`ClosureModule.level`), with a current record
(`Facts.view`) whose header imports (`UsageImport.imports`) and compiler-table digest (`UsageImport.table`) are those the
compile recorded. A row without data (a module loaded for its IR only) is pinned whole (`UsageSidecar.pins`), and a
record with no row at all describes nothing and fails. With `moduleFilesOnly`, for a composed closure: only the rows of
the closure's current module-system files, and no rows is no failure (Lake's `UsageSidecar.flatClosureMismatch?`).
-/
public def flatMismatch? (f : Facts m) (usage : UsageSidecar) (moduleFilesOnly : Bool) : m (Option String) := do
  if usage.closureFlat.isEmpty then
    return if moduleFilesOnly then none else some "its record has no closure rows"
  let entries : NameMap ClosureModule := f.closure.foldl (init := {}) fun s cm => s.insert cm.name cm
  for row in usage.closureFlat do
    let some cm := entries.find? row.module
      | if (← f.kind row.module) == .otherWorkspace then return some s!"{row.module} left the closure" else continue
    if moduleFilesOnly && !cm.isModuleFile then continue
    unless row.hasData do continue
    match cm.level with
    | .plain => pure ()
    | .exported => if row.importAll then return some s!"{row.module} is loaded at its exported level now"
    | .private => unless row.importAll do return some s!"{row.module} is loaded with its private part now"
    unless cm.workspace do continue
    let some imp ← f.view row.module | return some s!"{row.module} has no usage key that binds its records"
    unless row.imports? == some imp.imports do return some s!"the header imports of {row.module} changed"
    unless row.table? == some imp.table do return some s!"the compiler-table digest of {row.module} changed"
  return none
/-- Which part of the closure changed (LINUX-4034), as a `closure-changed` site's cause, with the table parts that
changed (`Lean.ModuleUsage.tableParts`, comma-separated, in that order): `closure-unrecorded` if a direct import has
no current record (`currentClosure` is `none`: nothing shows its closure; mapped to no key), else `closure-order` if a
direct import's module order changed and no part did, `closure-tables` if a table part did (the derived constants with
it or not) and the order did not, `closure-derived` if the derived constants alone did, `closure-both` if the order and
a part did (the direct imports' current parts against the ones the compile recorded, both `directClosureParts`:
`Facts.recordedClosureParts`), and `uncomputed` where the parts cannot tell: a direct import whose recorded or current
parts are missing, or parts that all agree although the closure changed (a module without digests). A harness refuses
`uncomputed`; it is never read as `closure-both`. It reads the direct imports' records and the module's key, never the
module's `.usage`: a decision that compiles for a changed closure does not read it. -/
public def closureCause (f : Facts m) : m (String × Option String) := do
  let mods := f.directModules
  let mut views : NameMap UsageImport := {}
  for mm in mods do
    let some imp ← f.view mm | return ("closure-unrecorded", none)
    views := views.insert mm imp
  let some (ro, rt) ← f.recordedClosureParts | return ("uncomputed", none)
  let some (co, ct) := directClosureParts mods views.find? | return ("uncomputed", none)
  let order := ro != co
  let changed := ModuleUsage.tableParts.mapIdx fun k _ => rt[k]? != ct[k]?
  let names := (ModuleUsage.tableParts.zip changed).filterMap fun (n, c) => if c then some n.toString else none
  let tables? := if names.isEmpty then none else some (",".intercalate names.toList)
  let derivedOnly := names == #["derivedConsts"]
  let cause := match order, !names.isEmpty with
    | true, true => "closure-both"
    | true, false => "closure-order"
    | false, true => if derivedOnly then "closure-derived" else "closure-tables"
    | false, false => "uncomputed"
  return (cause, tables?)

/-- Whether every name whose defining module the compile looked up, used or referred to resolves as before: each
workspace module of the closure provides the names it provided then (`providesDigest`), or the `.resolved` table shows
that its changes touch no name the compile resolved. A module-system file's provides are those of the view the decided
module loads (`Facts.view`), which its key binds; for a closure checked row by row (`flat`) with rows, only the modules
the compile loaded with data are asked (`loadedWithData?`). Returns the modules whose provides changed, with their
records (their kernel constants are `kernelDuplicate?`'s), or `none` if a name may resolve elsewhere. A module of
`joined`, which the closure join found joined the closure (`joinSets`), and whose names `joinContributions?` held to the
`.resolved` table, counts as one whose provides changed. -/
public def resolvedChanges? (f : Facts m) (usage : UsageSidecar) (flat : Bool) (joined : NameSet := {}) :
    m (Option (Array (Name × UsageImport))) := do
  let mut changed := #[]
  let mut table? : Option ModuleUsage.ResolvedTable := none
  let ds := usage.digested
  let loaded? := loadedWithData? usage flat
  let mut i := 0
  for cm in f.closure do
    unless cm.workspace do continue
    if let some loaded := loaded? then
      unless loaded.contains cm.name do continue
    let mm := cm.name
    if joined.contains mm then
      let some imp ← f.view mm | return none
      changed := changed.push (mm, imp)
      continue
    while h : i < ds.size do
      if Name.quickLt ds[i].1 mm then i := i + 1 else break
    let some (_, recorded) := ds[i]?.filter (·.1 == mm) | return none
    let some imp ← f.view mm | return none
    if imp.providesDigest == recorded then continue
    if usage.resolvedAll then return none
    if table?.isNone then table? ← f.resolved
    let some table := table? | return none
    let declared := (usage.used.binSearch (mm, #[]) (Name.quickLt ·.1 ·.1)).elim #[] (·.2.map (·.1))
    unless table.providerUnchanged mm imp.providedIds.get declared do return none
    if imp.indirectIds.get.any table.entries.contains then return none
    changed := changed.push (mm, imp)
  return some changed

/--
A kernel constant that a module of the closure whose provides changed (`changed`, from `resolvedChanges?`) declares
and that another declarer of the compile declares too, unless the compile depended on that module's copy (`used`
lists the name under it, as `Lean.ModuleUsage.moduleUsed` lists every declarer of each duplicate the import saw), as a
refusal; `none` if there is none. For such a name a fresh compile fails at the import (`throwAlreadyImported`) or at the
module's own declaration, or keeps a copy the compile did not depend on (`subsumesInfo`). The other declarers are the
decided module itself (the `.usage`'s `provides`), every other workspace module of the closure (a non-module file's
kernel constants are its record's `provides`, a module-system file's are `Facts.modsysKernel`) and every toolchain
module a fresh compile imports (`Facts.toolchainKernel`). A module that starts to declare a name has changed provides
unless it is a toolchain module, a module-system file or the decided module, so every new duplicate has a declarer this
checks.
Names are compared by `Name.hash`, so a collision only compiles; a kernel fact that cannot be read refuses. Asks no fact
when no changed module declares a constant the compile did not depend on, and no `toolchainKernel` when the toolchain
index (`Facts.toolchainIndex?`) shows that no toolchain module the compile imports declares a claimed constant.
-/
public def kernelDuplicate? (f : Facts m) (usage : UsageSidecar) (changed : Array (Name × UsageImport)) :
    m (Option Refusal) := do
  -- each kernel constant a changed module declares whose other copies the compile did not depend on, as its hash, with
  -- the changed modules that declare it
  let mut claims : Std.HashMap UInt64 (Array Name) := {}
  for (mm, imp) in changed do
    let declared := (usage.used.binSearch (mm, #[]) (Name.quickLt ·.1 ·.1)).elim #[] (·.2)
    for n in imp.provides.1 do
      if (declared.binSearch (n, default) (Name.quickLt ·.1 ·.1)).isSome then continue
      if usage.provides.1.binSearchContains n Name.quickLt then
        return some ({rule := "kernel-duplicate", module? := mm},
          s!"{mm}, whose provides changed, declares a kernel constant that it declares itself")
      claims := claims.alter n.hash fun ms? => some ((ms?.getD #[]).push mm)
  if claims.isEmpty then return none
  -- most constants of the closure and the toolchain are claimed by none, which the filter tells without a lookup
  let filter := claimFilter claims
  let claimer? (k : Name) (h : UInt64) : Option Name :=
    if claimFilterMayHave filter h then claims[h]?.bind (·.find? (· != k)) else none
  let duplicate (mm k : Name) : Refusal :=
    ({rule := "kernel-duplicate", module? := mm},
      s!"{mm}, whose provides changed, declares a kernel constant that {k} declares")
  let mut moduleFiles := #[]
  for cm in f.closure do
    unless cm.workspace do continue
    if cm.isModuleFile then
      moduleFiles := moduleFiles.push cm.name
      continue
    let some imp ← f.view cm.name
      | return some ({rule := "kernel-unread", module? := cm.name},
          s!"{cm.name}, of its closure, has no current usage record that gives its kernel constants")
    -- the low bits of each constant's hash first (`declaresClaimed`), and the claimer only on a hit
    if declaresClaimed filter claims cm.name imp then
      return some (duplicate ((imp.provides.1.findSome? (claimer? cm.name ·.hash)).getD cm.name) cm.name)
  unless moduleFiles.isEmpty do
    let kernels ← f.modsysKernel moduleFiles
    let mut i := 0
    for k in moduleFiles do
      -- an answer missing from `kernels` is one that cannot be read
      let some hs := kernels[i]?.join
        | return some ({rule := "kernel-unread", module? := k},
            s!"the kernel constants of {k}, a module-system file of its closure, cannot be read")
      if let some mm := hs.findSome? (claimer? k) then return some (duplicate mm k)
      i := i + 1
  -- The toolchain index (`Facts.toolchainIndex?`): when every root of the walk is complete in it, the walk reaches only
  -- modules it holds, so a claimed constant that no module of it declares has no toolchain declarer, and the walk need
  -- not run
  if let some ix := f.toolchainIndex? then
    if f.toolchainRoots.all ix.complete.contains && !claims.toArray.any (fun (h, _) => ix.declarers.contains h) then
      return none
  let some reached ← f.toolchainKernel
    | return some ({rule := "kernel-unread"}, "the kernel constants of the toolchain modules it imports cannot be read")
  for (t, hs, _) in reached do
    if let some mm := hs.findSome? (claimer? t) then return some (duplicate mm t)
  return none

/-- Whether every specialization-cache key the module looked up has the same providers in its closure as when Lean
compiled it (`Lean.ModuleUsage.specProviders` over the closure's modules' keys, each from the view the decided module
loads; for a closure checked row by row with rows, only the modules the compile loaded with data, `loadedWithData?`). -/
public def specProvidersUnchanged (f : Facts m) (usage : UsageSidecar) (flat : Bool) : m Bool := do
  if usage.specLookups.isEmpty then return true
  let loaded? := loadedWithData? usage flat
  let mut modules : Array (Name × Array (ModuleUsage.Digest × Name)) := #[]
  for cm in f.closure do
    if let some loaded := loaded? then
      unless loaded.contains cm.name do continue
    let some imp ← f.view cm.name | return false
    modules := modules.push (cm.name, imp.specKeys)
  return ModuleUsage.specProviders (usage.specLookups.map (·.1)) modules == usage.specLookups

/-- The first workspace module of the closure that has no current record that binds it, among those the compile read:
for a closure checked row by row with rows, those it loaded with data (`loadedWithData?`). -/
public def untrustedModule? (f : Facts m) (usage : UsageSidecar) (flat : Bool) : m (Option Name) := do
  let loaded? := loadedWithData? usage flat
  for cm in f.closure do
    unless cm.workspace do continue
    if let some loaded := loaded? then
      unless loaded.contains cm.name do continue
    if (← f.view cm.name).isNone then return some cm.name
  return none

/-- The current record of `mm`, a module that a row of the `.usage` names for `what` (as in "whose constants it used"):
`ok none` for a module to skip (a toolchain module), `ok (some imp)` for a module of the closure with a current
record, and the refusal otherwise: no current record, gone from the import closure, or unknown to the caller. -/
def rowView (f : Facts m) (mm : Name) (what : String) : m (Except Decision (Option UsageImport)) := do
  match ← f.kind mm with
  | .toolchain => return .ok none
  | .closure =>
    match ← f.view mm with
    | some imp => return .ok (some imp)
    | none =>
      let site : RefusalSite := {rule := "no-current-record", module? := mm, artifact? := ".usage"}
      return .error (.compile site s!"{mm}, {what}, has no current usage record")
  | .otherWorkspace =>
    let site : RefusalSite := {rule := "left-closure", module? := mm}
    return .error (.compile site s!"{mm}, {what}, is no longer in its import closure")
  | .unknown =>
    let site : RefusalSite := {rule := "unknown-module", module? := mm}
    return .error (.compile site s!"{mm}, {what}, is neither in its import closure nor in the toolchain")

/-- As `rowView`, for a row of the exported view (`Facts.viewE`) of a module the compile loaded with `import all`. -/
def rowViewE (f : Facts m) (mm : Name) (what : String) : m (Except Decision (Option UsageImport)) := do
  match ← f.kind mm with
  | .toolchain => return .ok none
  | .closure =>
    match ← f.viewE mm with
    | some imp => return .ok (some imp)
    | none =>
      let site : RefusalSite := {rule := "no-exported-view", module? := mm, artifact? := ".usekey"}
      return .error (.compile site s!"{mm}, {what}, has no current exported view")
  | .otherWorkspace =>
    let site : RefusalSite := {rule := "left-closure", module? := mm}
    return .error (.compile site s!"{mm}, {what}, is no longer in its import closure")
  | .unknown =>
    let site : RefusalSite := {rule := "unknown-module", module? := mm}
    return .error (.compile site s!"{mm}, {what}, is neither in its import closure nor in the toolchain")

/-- The registered name of the namespace table (`Lean.namespacesExt`), whose reads ask whether a namespace exists. -/
public def namespacesExtName : Name := `Lean.namespacesExt

/-- Whether the composed closure moved since the last compile (LINUX-4034, the closure join): a direct import's closure
changed (`closureChangedFast`, `currentClosure` against `Facts.recordedClosure`), one has no current record, or an edge
of the closure is stale (`edgesCurrent`: a module of the closure that the join kept keeps the record of its last
compile). `false` is the join's fast path: the closure holds the modules and tables of the last compile. -/
def closureMoved (f : Facts m) : m Bool := do
  if ← f.closureChangedFast then return true
  f.prefetch f.directModules
  let some closure ← currentClosure f | return true
  unless closure == (← f.recordedClosure) do return true
  f.prefetch (f.closure.map (·.name))
  return !(← edgesCurrent f)

/-- The modules that joined the closure since the last compile, the workspace modules of the closure that its `.usage`
does not list among the modules with digests (a key is written only when every module of the closure had digests,
`Module.writeUsekey`), and those that left it, listed there and no module of the closure now: for the closure join. -/
public def joinSets (f : Facts m) (usage : UsageSidecar) : NameSet × Array Name :=
  let digested : NameSet := usage.digested.foldl (fun s (n, _) => s.insert n) {}
  let inClosure : NameSet := f.closure.foldl (fun s c => s.insert c.name) {}
  let joined := f.closure.foldl (init := ({} : NameSet)) fun s c =>
    if c.workspace && !digested.contains c.name then s.insert c.name else s
  (joined, usage.digested.filterMap fun (n, _) => if inClosure.contains n then none else some n)

/-- `f` with each module of `departed` a workspace module outside the closure (`ModuleKind.otherWorkspace`), so that a
row naming it refuses (`rowView`), also when the module left the workspace, which `kind` cannot tell from a toolchain
module. -/
def departedAware (f : Facts m) (departed : Array Name) : Facts m :=
  if departed.isEmpty then f else
  let gone : NameSet := departed.foldl (·.insert ·) {}
  {f with kind := fun mm => if gone.contains mm then pure .otherWorkspace else f.kind mm}

/-- Whether the toolchain roots `recorded` (`JoinRecord.roots`) and `now` (`Facts.toolchainRoots`) reach the same
toolchain modules: at once if they are equal, else over the walk from `now` (`Facts.toolchainKernel`, each module with
its imports), which must hold every module `recorded` reaches, and which `recorded` must reach whole. A walk that cannot
be read answers `false`. -/
def toolchainSame (f : Facts m) (recorded now : Array Name) : m Bool := do
  if recorded == now then return true
  let some reached ← f.toolchainKernel | return false
  let edges : NameMap (Array Name) := reached.foldl (fun s (n, _, is) => s.insert n is) {}
  let mut seen : NameSet := {}
  let mut todo := recorded
  while !todo.isEmpty do
    let x := todo.back!
    todo := todo.pop
    if seen.contains x then continue
    let some is := edges.find? x | return false
    seen := seen.insert x
    todo := todo ++ is
  return reached.all (seen.contains ·.1)

/-- A module of the closure that provides a specialization-cache key the compile looked up (`UsageSidecar.specLookups`)
which a module before it in the closure provides too, or `none`: `specProviders` lists a key's providers by name, and
the one that wins is the last in import order, which the closure join does not pin. -/
def specMultiProvider? (f : Facts m) (usage : UsageSidecar) : m (Option Name) := do
  if usage.specLookups.isEmpty then return none
  let wanted : Std.HashSet ModuleUsage.Digest := usage.specLookups.foldl (fun s (k, _) => s.insert k) {}
  let mut seen : Std.HashSet ModuleUsage.Digest := {}
  for cm in f.closure do
    let some imp ← f.view cm.name | continue
    for (k, _) in imp.specKeys do
      if wanted.contains k then
        if seen.contains k then return some cm.name
        seen := seen.insert k
  return none

/-- The reason of the closure join's `unrecorded` fallback. -/
def joinUnrecorded : String :=
  "its import closure changed, and its usage key does not record the closure's compiler tables and toolchain modules \
    (`join`), so those cannot be checked"

/--
What the closure join (LINUX-4034) checks of a closure that moved (`closureMoved`) that no `.usage` records, against the
key's `JoinRecord`, before the module's `.usage` is read: so a decision that compiles for the closure's compiler tables
or toolchain modules reads no `.usage`, as the closure check before the join did not. `none` if all hold, else the
refusal:

- `closure-join` / `unrecorded`: the key has no `JoinRecord`, so the two checks below cannot run (the reads, and the
  checks of the joined and departed modules, `joinContributions?`, still could);
- `closure-join` / `toolchain`: the toolchain modules of the closure changed (`toolchainSame`), whose entries no
  workspace record covers;
- `no-current-record`, `closure-order`: a workspace module of the closure has no current record, or no place in the
  import order;
- `closure-join` / `tables`: the cross-module compiler tables changed (`joinTables`), which the compiler reads whole.
-/
def joinGate? (f : Facts m) : m (Option Decision) := do
  let some rec ← f.recordedJoin
    | return some (.compile {rule := "closure-join", cause? := "unrecorded"} joinUnrecorded)
  unless ← toolchainSame f rec.roots f.toolchainRoots do
    return some (.compile {rule := "closure-join", cause? := "toolchain"}
      "the toolchain modules of its import closure changed, whose entries no workspace record covers")
  let ws : NameSet := f.closure.foldl (fun s c => if c.workspace then s.insert c.name else s) {}
  let mut rows := #[]
  let mut placed : NameSet := {}
  for mm in ← f.importOrder do
    unless ws.contains mm do continue
    let some imp ← f.view mm
      | return some (.compile {rule := "no-current-record", module? := mm, artifact? := ".usage"}
          s!"{mm}, of its import closure, has no current usage record")
    rows := rows.push (mm, imp)
    placed := placed.insert mm
  if let some cm := f.closure.find? (fun c => c.workspace && !placed.contains c.name) then
    return some (.compile {rule := "closure-order", module? := cm.name}
      s!"the import order of {cm.name}, of its import closure, is unavailable")
  unless joinTables rows == rec.tables do
    return some (.compile {rule := "closure-join", cause? := "tables"}
      "a cross-module compiler table of its import closure changed, or their order did, which the compiler reads whole")
  return none

/--
What the closure join (LINUX-4034) checks of the modules that joined (`joined`) or left (`departed`) a closure that
moved (`joinSets`), once `joinGate?` passed and the `.usage` is read: what they give that no read names a provider of.
`none` if all hold, else the refusal:

- `resolved-changed` / `not-keyed`: the compile read every imported name (`resolvedAll`), and a module joined or left;
- `resolved-changed` / `joined`: a joined module provides a name the compile resolved, or looked up and missed (the
  `.resolved` table, `providerUnchanged` with no recorded group and no used copy), or gives a non-local attribute to one
  (`indirect`);
- `read-decl-entry` / `map-entry`: a joined module has an entry of a declaration-keyed extension under a name whose
  entry of that extension the compile read (`readDecls`, `readDeclsE`);
- `resolved-changed` / `departed`: a departed module provided a name the compile resolved (its `.resolved` group);
- `closure-join` / `spec-order`: a looked-up specialization key has two providers (`specMultiProvider?`).

Every other change of the closure reaches a read, which asks its question again over the current records.
-/
def joinContributions? (f : Facts m) (usage : UsageSidecar) (joined : NameSet) (departed : Array Name) :
    m (Option Decision) := do
  if usage.resolvedAll && (!joined.isEmpty || !departed.isEmpty) then
    return some (.compile
        {rule := "resolved-changed", cause? := ModuleUsage.WholeCause.notKeyed.name,
         construct? := constructsOf usage.wholeConstructs "resolved-all"}
      "it read every imported name, and a module joined or left its import closure")
  let mut table? : Option ModuleUsage.ResolvedTable := none
  let readKeys : Std.HashSet (Name × Name) :=
    usage.readDeclsE.foldl (fun s (ext, _, n, _) => s.insert (ext, n))
      (usage.readDecls.foldl (fun s (ext, _, n, _) => s.insert (ext, n)) {})
  for cm in f.closure do
    unless joined.contains cm.name do continue
    let mm := cm.name
    let some imp ← f.view mm
      | return some (.compile {rule := "no-current-record", module? := mm, artifact? := ".usage"}
          s!"{mm}, which joined its import closure, has no current usage record")
    if table?.isNone then table? ← f.resolved
    let some table := table?
      | return some (.compile {rule := "resolved-changed", module? := mm, cause? := "joined"}
          s!"{mm} joined its import closure, and no record shows the names it resolved")
    unless table.providerUnchanged mm imp.providedIds.get #[] && !imp.indirectIds.get.any table.entries.contains do
      return some (.compile {rule := "resolved-changed", module? := mm, cause? := "joined"}
        s!"{mm}, which joined its import closure, provides a name it looked up, whether it found it or not")
    if let some (ext, n, _) := imp.extDecls.find? fun (ext, n, _) => readKeys.contains (ext, n) then
      return some (.compile {rule := "read-decl-entry", module? := mm, extension? := ext, cause? := "map-entry"}
        s!"{mm}, which joined its import closure, has an {ext} entry of {n}, which it read")
  unless departed.isEmpty do
    if table?.isNone then table? ← f.resolved
    let some table := table?
      | return some (.compile {rule := "resolved-changed", module? := departed[0]?, cause? := "departed"}
          "a module left its import closure, and no record shows the names it resolved")
    if let some d := departed.find? fun d => table.modules.contains (some d) then
      return some (.compile {rule := "resolved-changed", module? := d, cause? := "departed"}
        s!"{d}, which left its import closure, provided a name it resolved")
  if let some mm ← specMultiProvider? f usage then
    return some (.compile {rule := "closure-join", cause? := "spec-order", module? := mm}
      s!"{mm} provides a specialization-cache key it looked up that another module of its closure provides too")
  return none

/-- The closure join's view of a decision, for its record: the modules that joined and left the closure. -/
public structure JoinInfo where
  joined : Array Name
  departed : Array Name

/-- `JoinInfo` of a decision over `f` (`joinSets`), or `none` when the closure join does not apply (the key is off, or
the closure is checked row by row) or the closure did not move (`closureMoved`). -/
public def joinInfo (f : Facts m) : m (Option JoinInfo) := do
  if !f.closureJoin || flatClosure f then return none
  if ← f.recordedFlat then return none
  unless ← closureMoved f do return none
  let .ok usage ← f.usage | return none
  let (joined, departed) := joinSets f usage
  return some {joined := (f.closure.filter (joined.contains ·.name)).map (·.name), departed}

/--
Decides a stale module from its facts: `keep` if nothing the module used changed meaning since Lean wrote its `.usage`,
and `compile` with the site and reason of the first refusal otherwise. The checks, in order:

- the module is eligible (`Facts.eligible`), and no module of its closure reaches a sealed module through `import all`
  (`sealBreach?`, over the edges the caller gives);
- the caller's `binding` and `modsys` checks;
- its closure is checked the way the last compile's was (`flatClosure` against `Facts.recordedFlat`), and for a
  composed one its import closure is the recorded one (`currentClosure` against `Facts.recordedClosure`), or, with the
  closure join (LINUX-4034, the key `closure-join`, `Facts.closureJoin`), a closure that moved (`closureMoved`) keeps
  the compiler tables and toolchain modules of the last compile (`joinGate?`), and the modules that joined or left it
  give no answer a read of the `.usage` names no provider of (`joinContributions?`): every check below then asks its
  question again over the closure now, and a row that names a departed module refuses (`departedAware`);
- its `.usage` (the caller's `usage`) is complete (`noskip`), its compile named no reader past the seal, and it covers
  the closure (`uncoveredModule?`);
- every workspace `extra` module is recorded, current, and unchanged (`Facts.extraOlean`, `moduleDigest`);
- for a closure checked row by row, every row is current (`flatMismatch?`); for a composed one, every edge of the
  closure is current (`edgesCurrent`) and so is every row of a module-system file; every name it resolved resolves as before
  (`resolvedChanges?`), and no module whose provides changed declares a kernel constant that another declarer of the
  compile declares (`kernelDuplicate?`, over `Facts.modsysKernel` and `Facts.toolchainKernel`);
- no workspace module of the closure read imported data past the seal (`sealedReadsReason?`);
- every by-name read, header read, entry read by declaration and by module, and every read over the closure in import
  order (all constants, states, scopes, instances) agrees with the current records;
- every constant it used has the same digest, and so does every read of a module it loaded with `import all` in that
  module's exported view (`Facts.viewE`); every specialization-cache key has the same providers, and every workspace
  module of the closure the compile read has a current record that binds it (`untrustedModule?`).

A name a row mentions that is a workspace module outside the closure refuses with `left-closure`, not as a missing
record (`rowView`).
-/
public def decide (f : Facts m) : m Decision := do
  if let .error (site, why) := f.eligible then return .compile site why
  if let some (mm, s, known) := sealBreach? f then
    return .compile {rule := "seal-breach", module? := mm} <|
      s!"{mm}, of its closure, can read imported data past the seal ({mm} reaches {s} through " ++
        (if known then "`import all`)" else "an import whose `import all` flag is unknown)")
  if let .error (site, why) ← f.binding then return .compile site why
  if let .error (site, why) ← f.modsys then return .compile site why
  -- the way the closure is checked follows from the kinds of the module and its direct imports, which can change while
  -- the module's own inputs do not (an import turns into a module-system file, or back)
  let flat ← f.recordedFlat
  unless flat == flatClosure f do
    return .compile {rule := "flat-changed"}
      "an import changed between a `module` file and a plain one, so its closure is checked another way"
  -- The closure join (LINUX-4034): for a composed closure, a closure that changed is no refusal; the decision asks
  -- its recorded questions again over the closure now, and checks what no `.usage` records (`joinContributions?`)
  let join := f.closureJoin && !flat
  let mut moved := false
  unless flat do
    if join then
      moved ← closureMoved f
      if moved then
        if let some d ← joinGate? f then return d
    else
      -- one site and reason whichever check finds it: the shortcut (`closureChangedFast`) may find a direct import
      -- with no record where the fold (`currentClosure`) finds one whose closure changed, or the reverse, and a caller
      -- that does not take the shortcut must decide the same
      let closureSite : m RefusalSite := do
        let (cause, tables?) ← closureCause f
        return {rule := "closure-changed", cause? := some cause, tables? := tables?}
      if ← f.closureChangedFast then return .compile (← closureSite) closureChanged
      f.prefetch f.directModules
      let some closure ← currentClosure f | return .compile (← closureSite) closureChanged
      unless closure == (← f.recordedClosure) do return .compile (← closureSite) closureChanged
  let usage ← match ← f.usage with
    | .ok usage => pure usage
    | .error (site, why) => return .compile site why
  if usage.noskip then
    return .compile {rule := "noskip", artifact? := ".usage"} <| match usage.recorderHeapFailure with
      | some why => s!"its usage record is incomplete: {why}"
      | none => "its usage record may be incomplete"
  unless usage.sealedReads.isEmpty do
    return .compile {rule := "sealed-reads"} <|
      s!"its compile read imported data past the seal ({sealedReadsText usage.sealedReads})"
  let (joined, departed) := if moved then joinSets f usage else ({}, #[])
  if moved then
    if let some d ← joinContributions? f usage joined departed then return d
  -- a departed module is no module of the closure, also when it left the workspace too (which `kind` cannot tell from a
  -- toolchain module): every row that names it refuses (`left-closure`)
  let f := departedAware f departed
  if let some mm := uncoveredModule? usage f.closure flat joined then
    return .compile {rule := "uncovered-closure", module? := mm} <|
      s!"a module of its closure had no usage digests when it was compiled ({mm})"
  for mm in usage.extra do
    let kind ← f.kind mm
    if kind == .toolchain then continue
    -- why the module was used: its own machinery or one declaration's data (`extraUses`, LINUX-4034)
    let (kind?, decl?) := extraUseOf usage.extraUses mm
    let some recorded ← f.extraRecorded mm
      | return .compile
          {rule := "extra-unrecorded", module? := mm, artifact? := ".usekey", useKind? := kind?,
           declaration? := decl?} <|
          s!"its usage key does not record {mm}, whose machinery it used"
    match ← rowView f mm "whose machinery it used" with
    | .error d => return d
    | .ok none => continue
    | .ok (some imp) =>
      let olean ← f.extraOlean mm
      unless olean && imp.moduleDigest == recorded do
        return .compile
          (if olean then {rule := "extra-changed", module? := mm, useKind? := kind?, declaration? := decl?}
           else {rule := "extra-changed", check? := "extraOlean", module? := mm, artifact? := ".olean",
                 useKind? := kind?, declaration? := decl?})
          s!"{mm}, whose machinery it used, changed"
  f.prefetch (f.closure.map (·.name))
  if flat then
    if let some why ← flatMismatch? f usage false then
      return .compile {rule := "closure-changed", check? := "flat"} <|
        s!"its import closure changed, so a name it looked up, used or referred to may resolve elsewhere ({why})"
  else
    -- with the join, `closureMoved` asked for the edges, and a stale edge is no refusal
    unless join do
      unless ← edgesCurrent f do
        return .compile {rule := "closure-edge"} "an import's closure changed after a module of its closure was compiled"
    if let some why ← flatMismatch? f usage true then
      return .compile {rule := "closure-edge", check? := "flat"} <|
        s!"a `module` file of its closure changed after a module of its closure was compiled ({why})"
  let some changed ← resolvedChanges? f usage flat joined
    | return .compile
        {rule := "resolved-changed", construct? := constructsOf usage.wholeConstructs "resolved-all",
         cause? := if usage.resolvedAll then some ModuleUsage.WholeCause.notKeyed.name else none}
        "a name it looked up, used or referred to may now resolve to another module"
  if let some (site, reason) ← kernelDuplicate? f usage changed then return .compile site reason
  for cm in f.closure do
    unless cm.workspace do continue
    if let some why := sealedReadsReason? (← f.view cm.name) then
      return .compile {rule := "sealed-reads-closure", module? := cm.name} s!"{cm.name}, of its closure, {why}"
  for (mm, n, recorded) in usage.found do
    match ← rowView f mm s!"whose declaration {n} it read by name" with
    | .error d => return d
    | .ok none => continue
    | .ok (some imp) =>
      let exact := (imp.ownTheorems.binSearch (n, ⟨0, 0⟩) ModuleUsage.nameDigestLt).map (·.2)
      let whole := (imp.own.find? n).map (ModuleUsage.kernelReadDigest · exact)
      unless (whole.any (·.vouchedEq recorded)) || (exact.map ModuleUsage.exactReadDigest).any (·.vouchedEq recorded) do
        return .compile {rule := "read-by-name", module? := mm} s!"a declaration it read by name, {n}, changed"
  for (mm, recorded) in usage.readHeaders do
    match ← rowView f mm "whose header it read" with
    | .error d => return d
    | .ok none => continue
    | .ok (some imp) =>
      unless imp.headerDigest.vouchedEq recorded do
        return .compile
            {rule := "read-header", module? := mm, cause? := ModuleUsage.WholeCause.notKeyed.name,
             construct? := constructsOf usage.wholeConstructs "header" (some mm)}
          s!"the ordered header of {mm} that it read changed"
  for (ext, mm, n, recorded) in usage.readDecls do
    match ← rowView f mm s!"whose {ext} entry of {n} it read" with
    | .error d => return d
    | .ok none => continue
    | .ok (some imp) =>
      let current := (imp.extDecls.binSearch (ext, n, ⟨0, 0⟩) ModuleUsage.twoNameDigestLt).map (·.2.2)
        |>.getD ModuleUsage.absentEntryDigest
      unless current.vouchedEq recorded do
        return .compile {rule := "read-decl-entry", module? := mm, extension? := ext}
          s!"the {ext} entry of {n} that it read changed"
  for (ext, mm, recorded) in usage.readModules do
    match ← rowView f mm s!"whose {ext} entries it read" with
    | .error d => return d
    | .ok none => continue
    | .ok (some imp) =>
      let current := (imp.extMods.find? (·.1 == ext)).map (·.2) |>.getD ModuleUsage.absentEntryDigest
      unless current.vouchedEq recorded do
        return .compile {rule := "read-module-entries", module? := mm, extension? := ext}
          s!"the {ext} entries of {mm} that it read changed"
  if usage.foundAll.isSome || !usage.readStates.isEmpty || !usage.readScopes.isEmpty ||
      !usage.readInstances.isEmpty || !usage.readTrees.isEmpty then
    let workspace : NameSet := f.closure.foldl (init := {}) fun s cm => if cm.workspace then s.insert cm.name else s
    -- The modules whose rows the compile digested, in its order: those it loaded with data, as it loaded them. A
    -- `module` file's compile loads a module where an import it can see first reaches it (`importModulesCore`), not
    -- where a depth-first walk of every import does (`importOrder`), so a closure checked row by row takes the
    -- compile's own order (`closureFlat`, whose rows `flatMismatch?` bound to the current headers above); any other
    -- closure loads every import, in `importOrder`.
    let loaded? := loadedWithData? usage flat
    let order ← if flat && !usage.closureFlat.isEmpty then
        pure <| usage.closureFlat.filterMap fun r => if r.hasData then some r.module else none
      else f.importOrder
    let mut current : Array (Name × UsageImport) := #[]
    let mut seen : NameSet := {}
    for dep in order do
      unless workspace.contains dep do continue
      let some imp ← f.view dep
        | return .compile {rule := "no-current-record", module? := dep, artifact? := ".usage"} <|
            s!"{dep}, whose imported data it read, has no current usage record"
      current := current.push (dep, imp)
      seen := seen.insert dep
    for cm in f.closure do
      if cm.workspace && !seen.contains cm.name && loaded?.all (·.contains cm.name) then
        return .compile {rule := "closure-order", module? := cm.name} <|
          s!"the import order of {cm.name}, whose imported data it read, is unavailable"
    let digest := ModuleUsage.readClosureDigest
    -- a read the record keeps whole names why (`WholeCause`): the record's `treeWhole` row, else that no key covers it
    let cause (ext : Name) : Option String := some (ModuleUsage.WholeCause.of usage.treeWhole ext).name
    if let some recorded := usage.foundAll then
      unless (digest (current.map fun (mm, imp) =>
          (mm, ModuleUsage.kernelModuleReadDigest imp.moduleDigest imp.ownTheorems))).vouchedEq recorded do
        return .compile {rule := "read-all", cause? := ModuleUsage.WholeCause.notKeyed.name}
          "it read every imported declaration, and a module of its closure changed"
    let stateRows := ModuleUsage.addKeyedRows current (·.extMods) id <|
      usage.readStates.foldl (fun rows (ext, _) => rows.insert ext #[]) {}
    for (ext, recorded) in usage.readStates do
      let now := digest (stateRows.getD ext #[])
      unless now.vouchedEq recorded do
        return .compile {rule := "read-states", extension? := ext, cause? := cause ext}
          s!"the {ext} entries of its closure changed"
    let scopeRows := ModuleUsage.addKeyedRows current (·.extScopes) (fun (e, n, d) => ((e, n), d)) <|
      usage.readScopes.foldl (fun rows (ext, ns, _) => rows.insert (ext, ns) #[]) {}
    for (ext, ns, recorded) in usage.readScopes do
      let rows := scopeRows.getD (ext, ns) #[]
      unless (digest rows).vouchedEq recorded do
        -- The closure join (LINUX-4034): a read of namespace `ns` (`Environment.isNamespace`, `registerNamespace`) asks
        -- whether the closure has it, which a toolchain module or a workspace module answers. A non-module file's
        -- imports are all private, so the answer is that alone: when a workspace module had a row and has one now, it
        -- was and is `true`, whichever modules joined or left. Otherwise it compiles (`namespace-presence`): the record
        -- does not say whether a toolchain module has `ns`.
        if f.closureJoin && !f.isModule && ext == namespacesExtName then
          if recorded != digest #[] && !rows.isEmpty then continue
          return .compile
              {rule := "read-scopes", extension? := ext, cause? := "namespace-presence", module? := rows[0]?.map (·.1)}
            s!"its closure gained or lost the last workspace module that has namespace {ns}, which it read"
        return .compile {rule := "read-scopes", extension? := ext, cause? := ModuleUsage.WholeCause.notKeyed.name}
          s!"the {ext} entries of namespace {ns} in its closure changed"
    -- why a key is read whole, if it is: the default set first, since a caller's set may hold the default set's keys too
    let offCause (k : ModuleUsage.UsageKey) : Option ModuleUsage.WholeCause :=
      if f.defaultOff.any (·.name == k.name) then some .defaultOff
      else if f.keysOff.any (·.name == k.name) then some .keyOff
      else none
    let offNote : Option ModuleUsage.WholeCause → ModuleUsage.UsageKey → String
      | some .defaultOff, k => s!", and its key {k.name} is in the release's default set"
      | _, _ => ""
    -- Instance lookups read by key (`readTrees` of kind `unify`) record their classes too (`readInstances`), the
    -- release's per-class form: with the instance key on the queries decide, with it read whole the classes do.
    let instKeyed := usage.readTrees.any (·.kind.key.name == ModuleUsage.UsageKey.inst.name)
    let instOff := if instKeyed then offCause .inst else none
    unless instKeyed && instOff.isNone do
      let instRows := ModuleUsage.addKeyedRows current (·.extInsts) id <|
        usage.readInstances.foldl (fun rows (cls, _) => rows.insert cls #[]) {}
      for (cls, recorded) in usage.readInstances do
        let now := digest (instRows.getD cls #[])
        unless now.vouchedEq recorded do
          return .compile
              {rule := "read-instances", extension? := instanceExtensionName,
               cause? := if instKeyed then instOff.map (·.name) else cause instanceExtensionName,
               key? := if instKeyed then some ModuleUsage.UsageKey.inst.name else none}
            s!"the instances of {cls} in its closure changed{offNote instOff .inst}"
    -- Index keys (LINUX-4034, Key 2 of LINUX-2693's finer keys): a trie of an indexed extension read by key compiles
    -- the module only when the entries that its recorded queries of that trie select changed
    -- (`Lean.ModuleUsage.treeSelectionDigest`). An unchanged closure digest of the whole extension shows that at once;
    -- a key read whole (`Facts.keysOff`, `Facts.defaultOff`) is decided by that digest alone, as the
    -- release before the key decided it, except instances, whose classes decide (above). Once a selection digest
    -- differs, `treeChangeSite` names what changed from the record's parts, whose positions are those of `current`:
    -- the writer's modules with digests, in the load order that the closure checks above bound to the compile's.
    unless usage.readTrees.isEmpty do
      let treeRows := ModuleUsage.addKeyedRows current (·.extMods) id <|
        usage.readTrees.foldl (fun rows r => rows.insert r.ext #[]) {}
      let closure := current.map fun (mm, imp) => (mm, imp.toOwnReadDigests.toImportReadDigests)
      for r in usage.readTrees do
        if (digest (treeRows.getD r.ext #[])).vouchedEq r.whole then continue
        if let some off := offCause r.kind.key then
          if r.kind.key.name == ModuleUsage.UsageKey.inst.name then continue
          return .compile
              {rule := "read-tree", extension? := r.ext, tree? := some r.trie.toNat, cause? := off.name,
               key? := some r.kind.key.name}
            s!"the {r.ext} entries of its closure changed{offNote (some off) r.kind.key}"
        let idx := usage.treeQueries.indexFor r.ext
        unless (ModuleUsage.treeSelectionDigest idx r.ext r.kind r.trie closure r.fixed).vouchedEq r.selection do
          let (site, note) := treeChangeSite usage.treeQueries r idx closure
          return .compile site s!"the {r.ext} trie {r.trie} entries that its index queries select changed{note}"
  f.prefetch <| ← usage.used.filterMapM fun (mm, _) => do
    return if (← f.kind mm) == .closure then some mm else none
  for (mm, consts) in usage.used, k in [0:usage.used.size] do
    match ← rowView f mm "whose constants it used" with
    | .error d => return d
    | .ok none => continue
    | .ok (some imp) =>
      for (c, d) in consts, j in [0:consts.size] do
        unless imp.own.find? c == some d do
          -- which part changed (LINUX-4034): the statement, else its unfolding status, else only the body, from the
          -- parts the compile recorded (`usedParts`) and the provider's now (`ownParts`); none if either is missing. A
          -- body-only change is `used-body-read` where a recorder saw the module read that body (`usedBodyReads`), else
          -- `used-body`, with the recorders that were on: until every body-read recorder is on (the bodies key), no
          -- record can show that the module did not read the body, so `used-body` is not yet a read the bodies key
          -- refines
          let bodyRead := (usage.usedBodyReads.find? (·.1 == mm)).any (·.2.contains c)
          let cause? := do
            let was ← (← usage.usedParts[k]?)[j]?
            let now ← imp.ownParts.find? c
            some <| if was.hi != now.hi then "used-statement" else if was.lo != now.lo then "used-unfolding"
              else if bodyRead then "used-body-read" else "used-body"
          let recorders? := if cause? == some "used-body" then some (",".intercalate usage.usedBodyRecorders.toList)
            else none
          -- a body-only change with no read of the body shown is the `bodies` key's to refine: while the default set
          -- holds that key, the reason names it
          let bodies := ModuleUsage.UsageKey.bodies.name
          let note := if cause? == some "used-body" && f.defaultOff.any (·.name == bodies) then
            s!", and its key {bodies} is in the release's default set" else ""
          return .compile
              {rule := "used-constant", module? := mm, declaration? := c, cause? := cause?, recorders? := recorders?}
            s!"a constant it used, {c}, changed meaning{note}"
  -- A module it loaded with `import all` it also saw at its exported level, in its public scope: those reads are checked
  -- against that module's exported view (`Facts.viewE`).
  for (mm, consts) in usage.usedE do
    match ← rowViewE f mm "whose exported constants it used" with
    | .error d => return d
    | .ok none => continue
    | .ok (some imp) =>
      for (c, d) in consts do
        unless imp.own.find? c == some d do
          return .compile {rule := "used-constant", check? := "exported", module? := mm} <|
            s!"a constant it used, {c}, changed meaning"
  for (mm, n, recorded) in usage.foundE do
    match ← rowViewE f mm s!"whose declaration {n} it read by name" with
    | .error d => return d
    | .ok none => continue
    | .ok (some imp) =>
      let exact := (imp.ownTheorems.binSearch (n, ⟨0, 0⟩) ModuleUsage.nameDigestLt).map (·.2)
      -- a name the exported view did not have when the compile looked it up is recorded absent
      let current := (imp.own.find? n).map (ModuleUsage.kernelReadDigest · exact) |>.getD ModuleUsage.absentEntryDigest
      unless current.vouchedEq recorded do
        return .compile {rule := "read-by-name", check? := "exported", module? := mm} <|
          s!"a declaration it read by name, {n}, changed"
  for (ext, mm, n, recorded) in usage.readDeclsE do
    match ← rowViewE f mm s!"whose {ext} entry of {n} it read" with
    | .error d => return d
    | .ok none => continue
    | .ok (some imp) =>
      let current := (imp.extDecls.binSearch (ext, n, ⟨0, 0⟩) ModuleUsage.twoNameDigestLt).map (·.2.2)
        |>.getD ModuleUsage.absentEntryDigest
      unless current.vouchedEq recorded do
        return .compile {rule := "read-decl-entry", check? := "exported", module? := mm, extension? := ext} <|
          s!"the {ext} entry of {n} that it read changed"
  for (ext, mm, recorded) in usage.readModulesE do
    match ← rowViewE f mm s!"whose {ext} entries it read" with
    | .error d => return d
    | .ok none => continue
    | .ok (some imp) =>
      let current := (imp.extMods.find? (·.1 == ext)).map (·.2) |>.getD ModuleUsage.absentEntryDigest
      unless current.vouchedEq recorded do
        return .compile {rule := "read-module-entries", check? := "exported", module? := mm, extension? := ext} <|
          s!"the {ext} entries of {mm} that it read changed"
  for (mm, recorded) in usage.readHeadersE do
    match ← rowViewE f mm "whose header it read" with
    | .error d => return d
    | .ok none => continue
    | .ok (some imp) =>
      unless imp.headerDigest.vouchedEq recorded do
        return .compile {rule := "read-header", check? := "exported", module? := mm} <|
          s!"the ordered header of {mm} that it read changed"
  for (mm, recorded) in usage.digestedE do
    match ← rowViewE f mm "whose exported names it saw" with
    | .error d => return d
    | .ok none => continue
    | .ok (some imp) =>
      unless imp.providesDigest == recorded do
        return .compile {rule := "exported-names", module? := mm} <|
          s!"the exported names of {mm}, which it loaded with import all, changed"
  unless ← specProvidersUnchanged f usage flat do
    return .compile {rule := "spec-providers"} "a specialization-cache key it looked up has other providers"
  if let some mm ← untrustedModule? f usage flat then
    return .compile {rule := "untrusted-closure-module", module? := mm, artifact? := ".usekey"} <|
      s!"{mm}, of its closure, has no usage key that binds its records to its .olean"
  return .keep

/-- `decide` over facts at hand. -/
public def decidePure (f : Facts Id) : Decision := decide f

/-- What a decision read of its facts, for the decision records: each scalar fact `ok`, `error`, `absent` or `notRead`,
and each module whose record (`Facts.view`) or `extra` `.olean` (`Facts.extraOlean`) it asked for. Noting never forces a
read: a fact `decide` did not ask for stays `notRead`. `kernelDisjoint` is the kernel facts (`Facts.modsysKernel` and
`Facts.toolchainKernel`): `error` once one could not be read, else `ok` once one was. `recordedClosure` is the recorded
closure and its parts (`Facts.recordedClosure`, `Facts.recordedClosureParts`) and the closure join's record
(`Facts.recordedJoin`), which one key gives. -/
public structure FactReads where
  scalars : Array (String × String) := #["binding", "modsys", "closureChangedFast", "recordedClosure", "recordedFlat",
    "usage", "resolved", "importOrder", "kernelDisjoint"].map (·, "notRead")
  views : NameMap Bool := {}
  /-- Each module whose exported view (`Facts.viewE`) the decision asked for, and whether it had one. -/
  viewsE : NameMap Bool := {}
  extraOleans : NameMap Bool := {}
  deriving Inhabited

/-- Notes the status of the scalar fact `fact`. -/
public def FactReads.set (r : FactReads) (fact status : String) : FactReads :=
  {r with scalars := r.scalars.map fun (k, v) => if k == fact then (k, status) else (k, v)}

/-- Notes a read of a kernel fact (`kernelDisjoint`), which could be read (`ok`) or not: `error` stays. -/
public def FactReads.setKernel (r : FactReads) (ok : Bool) : FactReads :=
  {r with scalars := r.scalars.map fun (k, v) =>
    if k == "kernelDisjoint" && v != "error" then (k, if ok then "ok" else "error") else (k, v)}

/-- The reads as JSON: each scalar fact's status, `views` and `viewsE` as the count of records read and the modules
without one, and `extraOlean` as the modules whose `.olean` was and was not the one the compile read. Names are
component arrays. -/
public def FactReads.toJson (r : FactReads) : Json :=
  let names (ns : List Name) : Json := .arr (ns.toArray.map ModuleUsage.nameToJson)
  let viewsJson (vs : NameMap Bool) : Json :=
    let absent := vs.toList.filterMap fun (n, ok) => if ok then none else some n
    Json.mkObj [("ok", Lean.toJson (vs.size - absent.length)), ("absent", names absent)]
  Json.mkObj <| r.scalars.toList.map (fun (k, v) => (k, Lean.toJson v)) ++ [
    ("views", viewsJson r.views), ("viewsE", viewsJson r.viewsE),
    ("extraOlean", Json.mkObj [
      ("ok", names (r.extraOleans.toList.filterMap fun (n, ok) => if ok then some n else none)),
      ("error", names (r.extraOleans.toList.filterMap fun (n, ok) => if ok then none else some n))])]

/-- `f` with each accessor noting what it read through `note` (`FactReads`), without changing what it answers. -/
public def Facts.recording (f : Facts m) (note : (FactReads → FactReads) → m Unit) : Facts m :=
  let status {α : Type} (r : Except Refusal α) (absent : RefusalSite → Bool := fun _ => false) : String :=
    match r with
    | .ok _ => "ok"
    | .error (site, _) => if absent site then "absent" else "error"
  { f with
    binding := do
      let r ← f.binding
      note (·.set "binding" (status r (·.artifact? == some ".usekey")))
      return r
    modsys := do let r ← f.modsys; note (·.set "modsys" (status r)); return r
    closureChangedFast := do let r ← f.closureChangedFast; note (·.set "closureChangedFast" "ok"); return r
    recordedClosure := do let r ← f.recordedClosure; note (·.set "recordedClosure" "ok"); return r
    recordedFlat := do let r ← f.recordedFlat; note (·.set "recordedFlat" "ok"); return r
    recordedClosureParts := do
      let r ← f.recordedClosureParts; note (·.set "recordedClosure" "ok"); return r
    recordedJoin := do let r ← f.recordedJoin; note (·.set "recordedClosure" "ok"); return r
    usage := do let r ← f.usage; note (·.set "usage" (status r)); return r
    resolved := do
      let r ← f.resolved
      note (·.set "resolved" (if r.isSome then "ok" else "absent"))
      return r
    importOrder := do let r ← f.importOrder; note (·.set "importOrder" "ok"); return r
    modsysKernel := fun ms => do
      let r ← f.modsysKernel ms
      note (·.setKernel (r.size == ms.size && r.all (·.isSome)))
      return r
    toolchainKernel := do
      let r ← f.toolchainKernel
      note (·.setKernel r.isSome)
      return r
    view := fun mm => do
      let r ← f.view mm
      note fun reads => {reads with views := reads.views.insert mm r.isSome}
      return r
    viewE := fun mm => do
      let r ← f.viewE mm
      note fun reads => {reads with viewsE := reads.viewsE.insert mm r.isSome}
      return r
    extraOlean := fun mm => do
      let r ← f.extraOlean mm
      note fun reads => {reads with extraOleans := reads.extraOleans.insert mm r}
      return r }

end UsageDecide

/-- The release's default set of keys read whole (`Facts.defaultOff`): `Lean.ModuleUsage.UsageKey.releaseDefaultOff`
with the keys a test adds through `LAKE_USAGE_KEYS_DEFAULT_OFF_TEST` (`UsageKey.parseList`; unset or empty: none), or
the error that names one it does not know, which fails the build. -/
public def usageKeysDefaultOff : BaseIO (Except String (Array ModuleUsage.UsageKey)) := do
  let some s ← IO.getEnv "LAKE_USAGE_KEYS_DEFAULT_OFF_TEST" | return .ok ModuleUsage.UsageKey.releaseDefaultOff
  return match ModuleUsage.UsageKey.parseList s with
    | .ok ks => .ok <| ks.foldl (init := ModuleUsage.UsageKey.releaseDefaultOff) fun acc k =>
      if acc.any (·.name == k.name) then acc else acc.push k
    | .error e => .error s!"LAKE_USAGE_KEYS_DEFAULT_OFF_TEST: {e}"

/-- The finer usage keys (`Lean.ModuleUsage.UsageKey`) that Lake's decisions read whole (`Facts.keysOff`): those
`LAKE_USAGE_KEYS_OFF` names, read with the parser the gate shares (`UsageKey.parseList`; unset or empty: none), with
the release's default set as `usageKeysDefaultOff` reads it, each once, in `UsageKey.all`'s order; or the error that
names a name either setting does not know, which fails the build. The one source of the set, for the decision and the
module's trace (`Lake.usageKeysOffTrace`), so lists that name the same keys give the same value. -/
public def usageKeysOff : BaseIO (Except String (Array ModuleUsage.UsageKey)) := do
  match ModuleUsage.UsageKey.parseList ((← IO.getEnv "LAKE_USAGE_KEYS_OFF").getD "") with
  | .error e => return .error ("LAKE_USAGE_KEYS_OFF: " ++ e)
  | .ok named =>
    match ← usageKeysDefaultOff with
    | .error e => return .error e
    | .ok dflt =>
      let off := named ++ dflt
      return .ok (ModuleUsage.UsageKey.all.filter fun k => off.any (·.name == k.name))

/-- What a stale module's usage records say about it (`Module.usageVerdict`). -/
public inductive UsageVerdict
  /-- Nothing the module used changed meaning, and every module of its closure has a trusted usage record: its
  compile is skipped. -/
  | upToDate
  /--
  Something the module used changed meaning, or its records cannot say that nothing did: it compiles.
  -/
  | compile (reason : String)

/-- The files a usage verdict (`Module.usageVerdict`) reads: a module's own, or a cached compile's. -/
public structure UsageFiles where
  usekey : FilePath
  usage : FilePath
  olean : FilePath
  resolved? : Option FilePath

/-- The module's own `.usekey`, `.usage`, `.resolved`, and `.olean`, in its build directory. -/
public def Module.usageFiles (mod : Module) : UsageFiles :=
  {usekey := mod.usekeyFile, usage := mod.usageFile, olean := mod.oleanFile, resolved? := some mod.resolvedFile}

/-- Whether the usage cutoff may keep `mod` at all (`UsageDecide.usageEligible`). -/
public def Module.usageEligible (mod : Module) : Except UsageDecide.Refusal Unit :=
  UsageDecide.usageEligible mod.name mod.shouldPrecompile

/-- The refusal of Lake's binding check at `artifact` (`Module.usageFacts`, `Module.eagerFacts`). -/
def bindingRefusal (mod : Name) (artifact reason : String) : UsageDecide.Refusal :=
  ({rule := "binding", check? := "binding", module? := mod, artifact? := artifact}, reason)

/-- The reason of Lake's `log` binding refusal (`Module.usageFacts`, `Module.eagerFacts`): the key is not of the
compile whose messages a keep would replay (`UsekeySidecar.log`). -/
def logRefusalText : String :=
  "its usage record is not from the compile whose messages its trace replays"

/-- The refusal of Lake's `modsys` check (`Module.usageFacts`, `Module.eagerFacts`): a part of a module-system file of
the closure that the key pins (`UsekeySidecar.pins`, `pinsHash`) changed. -/
def modsysRefusal (mod : Name) : UsageDecide.Refusal :=
  ({rule := "modsys", check? := "modsys", module? := mod}, "a part of a `module` file of its closure that its key pins changed")

/-- The refusal of Lake's `usage` check (`Module.usageFacts`, `Module.eagerFacts`). -/
def usageRefusal (mod : Name) : UsageDecide.Refusal :=
  ({rule := "usage-record", check? := "usage", module? := mod, artifact? := ".usage"},
    "its usage record is missing or is not the one its key was written from")

/-- The header edges of `m`, a workspace module of a closure (`UsageDecide.ClosureModule.imports`): those of its cell
(`ModuleCell.edges`) if the build has one in `facts`, else those of its header (`Module.input`, from `store`). -/
def closureEdges (facts : UsageFacts) (store : BuildStore) (m : Name) : JobM (Array UsageDecide.Edge) := do
  if let some c := facts.cell? m then return c.edges
  let some mod ← findModule? m | return #[]
  return (← (← fetchFrom store mod.input).await).imports.map .ofModuleImport

/-- Whether the closure join decides a changed closure in this build (LINUX-4034): no setting names the key
`closure-join` (`usageKeysOff`, which holds the release's default set). A setting that does not parse fails the
decision itself, so here it reads as on. -/
public def closureJoinOn : BaseIO Bool := do
  match ← usageKeysOff with
  | .ok ks => return !ks.any (·.name == ModuleUsage.UsageKey.closureJoin.name)
  | .error _ => return true

/--
The closure join's record of a compile of `mod` (`JoinRecord`, LINUX-4034), read now from the closure's current records
and headers as a decision reads them (`Module.usageFacts`): the cross-module compiler tables of the closure's workspace
modules in import order (`UsageDecide.joinTables`) and the toolchain roots of the headers
(`UsageDecide.toolchainRootsOf`). `none` if a workspace module of the closure has no current record or no place in the
import order. The build takes it before the compile and after, and the key keeps it only when the two agree
(`Module.writeUsekey`'s `join?`): another workspace can rebuild a dependency while the module compiles.
-/
public def Module.joinRecord (mod : Module) (presetup : ModulePreSetup) (importArts : NameMap ImportArtifacts) :
    JobM (Option JoinRecord) := do
  let snap ← usageFactsSnapshot
  let store ← getBuildStoreSnapshot
  let hashes ← ContentHashes.new
  let mut closure : Array UsageDecide.ClosureModule := Array.emptyWithCapacity importArts.size
  for (m, arts) in importArts do
    let workspace ← closureFindable snap m
    let imports ← if workspace then closureEdges snap store m else pure #[]
    closure := closure.push
      { name := m, isModuleFile := arts.isModuleSystem, workspace, imports, level := ImportView.of arts }
  let ws : NameSet := closure.foldl (fun s c => if c.workspace then s.insert c.name else s) {}
  let mut rows := #[]
  let mut placed : NameSet := {}
  for m in (← (← mod.transImports.fetch).await).map (·.name) do
    unless ws.contains m do continue
    let some (_, imp) ← importUsage? hashes importArts m | return none
    rows := rows.push (m, imp)
    placed := placed.insert m
  if closure.any (fun c => c.workspace && !placed.contains c.name) then return none
  return some {tables := UsageDecide.joinTables rows,
    roots := UsageDecide.toolchainRootsOf (presetup.directImports.map .ofModuleImport) closure}

/--
Lake's facts for a decision of `mod` (`UsageDecide.Facts`), read from `files` in `hashes`, the module's decision
(`ContentHashes`): its `.usekey` (read by `binding`, which later facts take, and which binds it to the module's local
inputs, to `log`, the log that a keep would replay (`UsekeySidecar.log`), and to the `.olean`), its `.usage` (as the
key names it), the
closure's records bound to their current outputs (`importUsage?`), and the build's view of which names are workspace
modules and of their headers (the closure's cells, else `findModule?` and `Module.input`). It passes the build's
memoization: the seal reach map (`BuildContext.sealReach`, extended with this decision's modules) and the toolchain
index (`KernelProviders.index`, which each walk of `toolchainKernel` joins).
-/
def Module.usageFacts (mod : Module) (presetup : ModulePreSetup) (importArts : NameMap ImportArtifacts)
    (hashes : ContentHashes) (log : Log) (files : UsageFiles) : JobM (UsageDecide.Facts JobM) := do
  let keyRef ← IO.mkRef (none : Option UsekeySidecar)
  let usageRef ← IO.mkRef (none : Option UsageSidecar)
  let getKey : JobM UsekeySidecar := do
    let some key ← keyRef.get | error s!"{mod.name}: usage decision read its key before binding it"
    return key
  let getUsage : JobM UsageSidecar := do
    let some usage ← usageRef.get | error s!"{mod.name}: usage decision read its usage before binding it"
    return usage
  let ws ← getWorkspace
  let snap ← usageFactsSnapshot
  let store ← getBuildStoreSnapshot
  let mut closure := Array.emptyWithCapacity importArts.size
  for (m, arts) in importArts do
    let workspace ← closureFindable snap m
    let imports ← if workspace then closureEdges snap store m else pure #[]
    closure := closure.push
      { name := m, isModuleFile := arts.isModuleSystem, workspace, imports, level := ImportView.of arts }
  let ctx ← getBuildContext
  let keysOff ← match ← usageKeysOff with
    | .ok ks => pure ks
    | .error e => error e
  let defaultOff ← match ← usageKeysDefaultOff with
    | .ok ks => pure ks
    | .error e => error e
  let f : UsageDecide.Facts JobM := {
    module := mod.name
    eligible := mod.usageEligible
    directImports := presetup.directImports.map .ofModuleImport
    closure
    isModule := presetup.isModule
    keysOff
    defaultOff
    binding := do
      let some key ← readUsageSidecar UsekeySidecar usekeyVersion files.usekey
        | return .error (bindingRefusal mod.name ".usekey" "it has no usage key")
      keyRef.set key
      if key.localHash != presetup.localTrace.hash then
        return .error (bindingRefusal mod.name "local-trace" "its local inputs changed")
      unless key.log == logDigest log do
        return .error (bindingRefusal mod.name "log" logRefusalText)
      unless (← contentHash hashes files.olean) == key.olean do
        return .error (bindingRefusal mod.name ".olean" "its usage record describes another .olean")
      return .ok ()
    modsys := do
      let key ← getKey
      unless (← pinsHash hashes importArts key.pins) == key.modsys do
        return .error (modsysRefusal mod.name)
      return .ok ()
    closureChangedFast := do
      if let some changed ← changedDirectImport? hashes presetup importArts (← getKey) files.usekey then
        hashes.changedImport.set (some changed)
        return true
      return false
    recordedClosure := return (← getKey).closure
    recordedFlat := return (← getKey).flat
    recordedClosureParts := return (← getKey).directClosureParts?
    recordedJoin := return (← getKey).join?
    usage := do
      let some (usage, _) ← readOwnUsage files.usage (expected? := (← getKey).usage)
        | return .error (usageRefusal mod.name)
      usageRef.set usage
      return .ok usage
    view := fun m => return (← importUsage? hashes importArts m).map (·.2)
    viewE := fun m => importUsageE? hashes importArts m
    kind := fun m => do
      if importArts.contains m then
        return if ← closureFindable snap m then .closure else .toolchain
      return if (ws.findModule? m).isSome then .otherWorkspace else .toolchain
    extraRecorded := fun m => return ((← getKey).extra.find? m).map (·.2)
    extraOlean := fun m => do
      let some (olean, _) ← importUsage? hashes importArts m | return false
      let some (oleanHash, _) := (← getKey).extra.find? m | return false
      return (← contentHash hashes olean) == oleanHash
    prefetch := fun ms => readImports hashes importArts ms
    importOrder := return (← (← mod.transImports.fetch).await).map (·.name)
    resolved := do
      match files.resolved? with
      | some resolvedFile => readResolvedSidecar (← getUsage) resolvedFile
      | none => return none
    modsysKernel := fun ms => modsysKernels hashes importArts ms
    -- each walk joins the build's toolchain index
    toolchainKernel := do
      let r ← toolchainKernel presetup hashes importArts
      if let some reached := r then
        let inWorkspace (n : Name) := (ws.findModule? n).isSome
        ctx.kernelProviders.atomically (modify fun s => {s with index := s.index.add reached inWorkspace})
      return r
  }
  -- the build's memoization: the seal reach map with this decision's modules, and the toolchain index so far
  let reach ← ctx.sealReach.atomically do
    let r := UsageDecide.sealReachOf f (← get)
    set r
    return r
  let index := (← ctx.kernelProviders.atomically get).index
  return {f with sealReach? := some reach, toolchainIndex? := some index}

/-- How the eager run reads (`Module.eagerFacts`, `LAKE_USAGE_DECIDE_EAGER`). -/
inductive EagerMode where
  /-- As the files and headers say (any value of the variable but the others'). -/
  | plain
  /-- The control `perturb`: the binding hashes the `.olean`'s bytes with the last byte changed. -/
  | perturb
  /-- The control `drop-import-all`: every edge's `import all` flag is dropped, the shape of
  `parity.py --drop-import-all`; a module that reaches a sealed module through `import all` then refuses elsewhere. -/
  | dropImportAll
  /-- `buck`: the gate's input as it is today, edges with module names only and every `import all` flag unknown. -/
  | buck
  /-- The control `poison-cache`: before the lazy decision, the build's cached parse of the module's own `.usekey`
  records another `.olean` (`poisonUsekeyParse`), the file left as it is; the eager reader reads as `plain` does. -/
  | poisonCache
  /-- The control `drop-views-e`: every exported view (`Facts.viewE`) answers no record. -/
  | dropViewsE
  deriving BEq

/--
`Facts Id` for a decision of `mod` read eagerly from `files` and the closure's files (`importArts`), as the merge-queue
gate reads its facts: every fact `decide` can ask, read before it decides, from the files' bytes, with no record,
parse or hash that the build's caches or the lazy decision (`Module.usageFacts`) hold. The module's key and the
closure's records are read and parsed from their bytes (`readUsageSidecarFresh`), not from the build's parse cache; the
binding and the `modsys` pin (`UsekeySidecar.pins`) hash the files' bytes (`ModuleUsage.fileDigest`); each closure
module's record is its key's view at the level the decided module loads it (`keyView`), bound to the bytes of the
outputs the key records for that view, and a module-system file's exported view is bound to its `.olean`'s bytes; the
kinds are found, and the `extra` records and `.olean`s read, for every module the `.usage` names; a module-system file's
kernel constants are read from its `.olean` parts, which must have the same bytes before and after the read. The toolchain modules'
kernel constants come from the build's cache (`Lake.toolchainKernel`), as the Lean githash pins them, and the import
order from the build's module graph; the edges come from each module's header (`Module.input`). The shortcut
`closureChangedFast` is not taken. A fact that cannot be read answers a refusal (`eager-unread`). The controls of the
eager run and the gate's input today (`EagerMode`) change one input.
-/
def Module.eagerFacts (mod : Module) (presetup : ModulePreSetup) (importArts : NameMap ImportArtifacts)
    (log : Log) (files : UsageFiles) (mode : EagerMode) : JobM (UsageDecide.Facts Id) := do
  let ws ← getWorkspace
  let unread (fact : String) : UsageDecide.Refusal :=
    ({rule := "eager-unread", check? := fact, module? := mod.name}, s!"the eager read of its fact {fact} failed")
  let key? ← readUsageSidecarFresh UsekeySidecar usekeyVersion files.usekey
  let oleanDigest ← if mode == .perturb then do
      let bytes ← IO.FS.readBinFile files.olean
      let last := bytes.size - 1
      let bytes := if bytes.size > 0 then bytes.set! last (bytes.get! last ^^^ 1) else bytes.push 1
      pure (ModuleUsage.fileDigestOfBytes bytes)
    else ModuleUsage.fileDigest files.olean
  let binding : Except UsageDecide.Refusal Unit := match key? with
    | none => .error (bindingRefusal mod.name ".usekey" "it has no usage key")
    | some key =>
      if key.localHash != presetup.localTrace.hash then
        .error (bindingRefusal mod.name "local-trace" "its local inputs changed")
      else if key.log != logDigest log then
        .error (bindingRefusal mod.name "log" logRefusalText)
      else if oleanDigest != key.olean then
        .error (bindingRefusal mod.name ".olean" "its usage record describes another .olean")
      else .ok ()
  -- the pin of the parts of the closure's module-system files that the key pins, as `pinsHash` encodes it, from their
  -- bytes
  let modsys : Except UsageDecide.Refusal Unit ← match key? with
    | none => pure (.error (unread "modsys"))
    | some key => do
      let mut pin := ({} : ModuleUsage.Enc).nat key.pins.size
      for (m, whole) in key.pins do
        pin := pin.name m |>.bool whole
        match importArts.find? m with
        | none => pin := pin.u8 0
        | some arts =>
          let parts := arts.toArrays
          let paths := if whole then parts.flatten else parts[1]?.getD #[]
          pin := pin.u8 1 |>.nat paths.size
          for path in paths do
            pin := pin.digest (← ModuleUsage.fileDigest path)
      pure (if pin.finish == key.modsys then .ok () else .error (modsysRefusal mod.name))
  let usage? ← match key? with
    | some key => do
      let r ← readOwnUsage files.usage (expected? := key.usage)
      pure (r.map (·.1))
    | none => pure none
  -- the edges of each header, with every `import all` flag dropped for the control `dropImportAll`
  let edge (i : ModuleImport) : UsageDecide.Edge :=
    let e := UsageDecide.Edge.ofModuleImport i
    match mode with
    | .dropImportAll => {e with importAll := some false}
    | .buck => {e with importAll := none}
    | _ => e
  let store ← getBuildStoreSnapshot
  let mut closure := Array.emptyWithCapacity importArts.size
  for (m, arts) in importArts do
    let mod? ← findModule? m
    let imports ← match mod? with
      | some mod => do pure ((← (← fetchFrom store mod.input).await).imports.map edge)
      | none => pure #[]
    closure := closure.push
      { name := m, isModuleFile := arts.isModuleSystem, workspace := mod?.isSome, imports, level := ImportView.of arts }
  -- each closure module's record at the level the decided module loads it, bound to the bytes of the outputs its key
  -- records for that view; and each module-system file's exported view, bound to its `.olean`'s bytes
  let mut views : NameMap UsageImport := {}
  let mut viewsE : NameMap UsageImport := {}
  for (m, arts) in importArts do
    let some olean := arts.olean? | continue
    let some key ← readUsageSidecarFresh UsekeySidecar usekeyVersion (olean.withExtension "usekey") | continue
    let oleanNow ← ModuleUsage.fileDigest olean
    if let some (binding, imp) := keyView arts olean key then
      if ← binding.allM fun (p, d) => return (← ModuleUsage.fileDigest p) == d then
        views := views.insert m imp
    if let some imp := key.importerE? then
      if oleanNow == key.olean then viewsE := viewsE.insert m imp
  -- the kind of every module the closure holds or the `.usage` names, and its `extra` modules' `.olean`s
  let mut names : NameSet := importArts.foldl (fun s m _ => s.insert m) {}
  let mut extraOleans : NameMap Bool := {}
  if let some u := usage? then
    for (mm, _, _) in u.found do names := names.insert mm
    for (mm, _) in u.readHeaders do names := names.insert mm
    for (_, mm, _, _) in u.readDecls do names := names.insert mm
    for (_, mm, _) in u.readModules do names := names.insert mm
    for (mm, _) in u.used do names := names.insert mm
    for (mm, _) in u.usedE do names := names.insert mm
    for (mm, _, _) in u.foundE do names := names.insert mm
    for (_, mm, _, _) in u.readDeclsE do names := names.insert mm
    for (_, mm, _) in u.readModulesE do names := names.insert mm
    for (mm, _) in u.readHeadersE do names := names.insert mm
    for (mm, _) in u.digestedE do names := names.insert mm
    for r in u.closureFlat do names := names.insert r.module
    for mm in u.extra do
      names := names.insert mm
      let ok ← match key?.bind (·.extra.find? mm), (importArts.find? mm).bind (·.olean?) with
        | some (oleanHash, _), some olean => do
          let d ← ModuleUsage.fileDigest olean
          pure (views.contains mm && d == oleanHash)
        | _, _ => pure false
      extraOleans := extraOleans.insert mm ok
  let mut kinds : NameMap UsageDecide.ModuleKind := {}
  for mm in names do
    let k : UsageDecide.ModuleKind ← do
      if importArts.contains mm then
        pure (if (← findModule? mm).isSome then .closure else .toolchain)
      else
        pure (if (ws.findModule? mm).isSome then .otherWorkspace else .toolchain)
    kinds := kinds.insert mm k
  let importOrder := (← (← mod.transImports.fetch).await).map (·.name)
  let resolved ← match files.resolved?, usage? with
    | some resolvedFile, some u => readResolvedSidecar u resolvedFile
    | _, _ => pure none
  -- the module-system files' kernel constants, for the modules `decide` asks for, in closure order
  let moduleFiles := closure.filter (fun c => c.workspace && c.isModuleFile) |>.map (·.name)
  let githashOk := (← getLeanInstall).githash == Lean.githash
  let kernels ← moduleFiles.mapM fun mm => do
    let some arts := importArts.find? mm | return none
    unless githashOk do return none
    let parts := arts.oleanParts false
    if parts.isEmpty then return none
    let before ← (parts.mapM ModuleUsage.fileDigest : IO _)
    let some (hs, _) ← readKernelProvides (readModuleDataParts parts) | return none
    -- the parts must still have the bytes they had before the read: another writer may have replaced them meanwhile
    let after ← (parts.mapM ModuleUsage.fileDigest : IO _)
    unless after == before do return none
    return some hs
  let reached ← toolchainKernel presetup (← ContentHashes.new) importArts
  let keysOff ← match ← usageKeysOff with
    | .ok ks => pure ks
    | .error e => error e
  let defaultOff ← match ← usageKeysDefaultOff with
    | .ok ks => pure ks
    | .error e => error e
  return {
    module := mod.name, eligible := mod.usageEligible, closure, isModule := presetup.isModule, keysOff, defaultOff
    directImports := presetup.directImports.map edge
    binding := pure binding
    modsys := pure modsys
    closureChangedFast := pure false
    recordedClosure := pure (key?.elim default (·.closure))
    recordedFlat := pure (key?.elim false (·.flat))
    recordedClosureParts := pure (key?.bind (·.directClosureParts?))
    recordedJoin := pure (key?.bind (·.join?))
    usage := pure (match key?, usage? with
      | none, _ => .error (unread "usage")
      | some _, none => .error (usageRefusal mod.name)
      | some _, some u => .ok u)
    view := fun mm => pure (views.find? mm)
    viewE := fun mm => pure (if mode == .dropViewsE then none else viewsE.find? mm)
    kind := fun mm => pure ((kinds.find? mm).getD .unknown)
    extraRecorded := fun mm => pure ((key?.bind (·.extra.find? mm)).map (·.2))
    extraOlean := fun mm => pure ((extraOleans.find? mm).getD false)
    prefetch := fun _ => pure ()
    importOrder := pure importOrder
    resolved := pure resolved
    modsysKernel := fun ms => pure (if ms == moduleFiles then kernels else ms.map fun _ => none)
    toolchainKernel := pure reached
  }

/-- Whether a build compares each usage decision with `decidePure` on facts read eagerly from the same files
(`LAKE_USAGE_DECIDE_EAGER`, for tests), and how (`EagerMode`): `none` if the variable is unset or empty. -/
def decideEager? : BaseIO (Option EagerMode) := do
  match ← IO.getEnv "LAKE_USAGE_DECIDE_EAGER" with
  | none | some "" => return none
  | some "perturb" => return some .perturb
  | some "drop-import-all" => return some .dropImportAll
  | some "buck" => return some .buck
  | some "poison-cache" => return some .poisonCache
  | some "drop-views-e" => return some .dropViewsE
  | some _ => return some .plain

/-- The fact whose read threw during a decision (`Facts.noteThrows`): its name (`FactReads`' names, or `kind`,
`extraRecorded` and `prefetch`), and the module it was read for, if any. -/
abbrev FailedRead := String × Option Name

/-- `f` with each accessor that throws noting `error` for its fact through `note` (a view or an `extra` `.olean` as
not read: absent) and the fact in `failed`, then throwing again, so that the decision record keeps an attempt whose read
failed (`Module.usageVerdict`). It changes neither an answer nor an exception. -/
def UsageDecide.Facts.noteThrows (f : UsageDecide.Facts JobM)
    (note : (UsageDecide.FactReads → UsageDecide.FactReads) → JobM Unit) (failed : IO.Ref (Option FailedRead)) :
    UsageDecide.Facts JobM :=
  let guard {α : Type} (fact : String) (module? : Option Name) (onThrow : UsageDecide.FactReads → UsageDecide.FactReads)
      (x : JobM α) : JobM α := do
    try x catch e =>
      note onThrow
      failed.set (some (fact, module?))
      throw e
  let scalar {α : Type} (fact : String) (x : JobM α) : JobM α := guard fact none (·.set fact "error") x
  { f with
    binding := scalar "binding" f.binding
    modsys := scalar "modsys" f.modsys
    closureChangedFast := scalar "closureChangedFast" f.closureChangedFast
    recordedClosure := scalar "recordedClosure" f.recordedClosure
    recordedFlat := scalar "recordedFlat" f.recordedFlat
    recordedClosureParts := scalar "recordedClosure" f.recordedClosureParts
    recordedJoin := scalar "recordedClosure" f.recordedJoin
    usage := scalar "usage" f.usage
    view := fun mm => guard "views" (some mm) (fun r => {r with views := r.views.insert mm false}) (f.view mm)
    viewE := fun mm => guard "viewsE" (some mm) (fun r => {r with viewsE := r.viewsE.insert mm false}) (f.viewE mm)
    kind := fun mm => guard "kind" (some mm) id (f.kind mm)
    extraRecorded := fun mm => guard "extraRecorded" (some mm) id (f.extraRecorded mm)
    extraOlean := fun mm =>
      guard "extraOlean" (some mm) (fun r => {r with extraOleans := r.extraOleans.insert mm false}) (f.extraOlean mm)
    prefetch := fun ms => guard "prefetch" none id (f.prefetch ms)
    importOrder := scalar "importOrder" f.importOrder
    resolved := scalar "resolved" f.resolved
    modsysKernel := fun ms => guard "modsysKernel" none (·.setKernel false) (f.modsysKernel ms)
    toolchainKernel := guard "toolchainKernel" none (·.setKernel false) f.toolchainKernel }

/-- The answers a decision's facts gave, each fact by its arguments (`Facts.memoize`), for the replay of the decision
through `decidePure` (`Module.usageDecision`). -/
structure FactMemo where
  binding? : Option (Except UsageDecide.Refusal Unit) := none
  modsys? : Option (Except UsageDecide.Refusal Unit) := none
  closureChangedFast? : Option Bool := none
  recordedClosure? : Option ModuleUsage.Digest := none
  recordedFlat? : Option Bool := none
  recordedClosureParts? : Option (Option (ModuleUsage.Digest × Array ModuleUsage.Digest)) := none
  recordedJoin? : Option (Option JoinRecord) := none
  usage? : Option (Except UsageDecide.Refusal UsageSidecar) := none
  views : NameMap (Option UsageImport) := {}
  viewsE : NameMap (Option UsageImport) := {}
  kinds : NameMap UsageDecide.ModuleKind := {}
  extraRecorded : NameMap (Option ModuleUsage.Digest) := {}
  extraOleans : NameMap Bool := {}
  importOrder? : Option (Array Name) := none
  resolved? : Option (Option ModuleUsage.ResolvedTable) := none
  /-- Each `modsysKernel` question, by the modules it was asked for, with its answer. -/
  modsysKernel : Array (Array Name × Array (Option (Array UInt64))) := #[]
  toolchainKernel? : Option (Option (Array (Name × Array UInt64 × Array Name))) := none

/-- `f` with each answer noted in `memo` (`FactMemo`), unchanged. -/
def UsageDecide.Facts.memoize (f : UsageDecide.Facts JobM) (memo : IO.Ref FactMemo) : UsageDecide.Facts JobM :=
  let noting {α : Type} (x : JobM α) (set : FactMemo → α → FactMemo) : JobM α := do
    let r ← x
    memo.modify (set · r)
    return r
  { f with
    binding := noting f.binding fun m r => {m with binding? := some r}
    modsys := noting f.modsys fun m r => {m with modsys? := some r}
    closureChangedFast := noting f.closureChangedFast fun m r => {m with closureChangedFast? := some r}
    recordedClosure := noting f.recordedClosure fun m r => {m with recordedClosure? := some r}
    recordedFlat := noting f.recordedFlat fun m r => {m with recordedFlat? := some r}
    recordedClosureParts := noting f.recordedClosureParts fun m r => {m with recordedClosureParts? := some r}
    recordedJoin := noting f.recordedJoin fun m r => {m with recordedJoin? := some r}
    usage := noting f.usage fun m r => {m with usage? := some r}
    view := fun mm => noting (f.view mm) fun m r => {m with views := m.views.insert mm r}
    viewE := fun mm => noting (f.viewE mm) fun m r => {m with viewsE := m.viewsE.insert mm r}
    kind := fun mm => noting (f.kind mm) fun m r => {m with kinds := m.kinds.insert mm r}
    extraRecorded := fun mm => noting (f.extraRecorded mm) fun m r =>
      {m with extraRecorded := m.extraRecorded.insert mm r}
    extraOlean := fun mm => noting (f.extraOlean mm) fun m r => {m with extraOleans := m.extraOleans.insert mm r}
    importOrder := noting f.importOrder fun m r => {m with importOrder? := some r}
    resolved := noting f.resolved fun m r => {m with resolved? := some r}
    modsysKernel := fun ms => noting (f.modsysKernel ms) fun m r => {m with modsysKernel := m.modsysKernel.push (ms, r)}
    toolchainKernel := noting f.toolchainKernel fun m r => {m with toolchainKernel? := some r} }

/-- How a build replays each usage decision (`LAKE_USAGE_DECIDE_REPLAY`, `decideReplay?`). -/
inductive ReplayMode where
  /-- From every answer the decision's facts gave (any value of the variable but the controls'). -/
  | plain
  /-- The control `drop-views`: every view answers no record. -/
  | dropViews
  /-- The control `drop-closure-fast`: the replay loses the recorded answer of the closure shortcut
  (`Facts.closureChangedFast`). -/
  | dropClosureFast
  /-- The control `flip-flat`: the replay negates the recorded answer of `Facts.recordedFlat`. -/
  | flipFlat
  /-- The control `flip-module`: the replay negates `Facts.isModule`. -/
  | flipModule
  /-- The control `swap-levels`: the replay gives each closure module loaded at its exported level its private level,
  and the reverse (`ClosureModule.level`). -/
  | swapLevels
  deriving BEq

/-- Facts in `n` that answer every question as `memo` noted it, with the fields of `f` that are not questions, and
call `missing` with each question the noted decision did not answer: the replay of the decision (`FactMemo.facts`) and
its audit (`FactMemo.unrecorded`), which share these answers. An unrecorded question gets a stand-in answer (a refusal
of rule `replay-unread`, or an ordinary value), which can equal the real one, so only `missing` shows that it was
asked. The controls (`ReplayMode`) change one fact. -/
def FactMemo.factsWith {n : Type → Type} [Monad n] (memo : FactMemo) (f : UsageDecide.Facts JobM) (mode : ReplayMode)
    (missing : String → n Unit) : UsageDecide.Facts n :=
  let memo := if mode == .dropClosureFast then {memo with closureChangedFast? := none} else memo
  let unread (fact : String) : UsageDecide.Refusal :=
    ({rule := "replay-unread", check? := fact}, s!"the decision did not read its fact {fact}")
  let ask {α : Type} (question : String) (answer? : Option α) (standIn : α) : n α :=
    match answer? with
    | some a => pure a
    | none => do missing question; pure standIn
  let closure := if mode != .swapLevels then f.closure else f.closure.map fun c =>
    {c with level := match c.level with | .exported => .private | .private => .exported | .plain => .plain}
  { module := f.module, eligible := f.eligible, closure, isModule := f.isModule != (mode == .flipModule)
    directImports := f.directImports, toolchainIndex? := f.toolchainIndex?, sealReach? := f.sealReach?
    keysOff := f.keysOff, defaultOff := f.defaultOff
    binding := ask "binding" memo.binding? (.error (unread "binding"))
    modsys := ask "modsys" memo.modsys? (.error (unread "modsys"))
    closureChangedFast := ask "closureChangedFast" memo.closureChangedFast? true
    recordedClosure := ask "recordedClosure" memo.recordedClosure? default
    recordedFlat := do
      let flat ← ask "recordedFlat" memo.recordedFlat? false
      pure (flat != (mode == .flipFlat))
    recordedClosureParts := ask "recordedClosureParts" memo.recordedClosureParts? none
    recordedJoin := ask "recordedJoin" memo.recordedJoin? none
    usage := ask "usage" memo.usage? (.error (unread "usage"))
    view := fun mm => if mode == .dropViews then pure none else ask s!"view {mm}" (memo.views.find? mm) none
    viewE := fun mm => if mode == .dropViews then pure none else ask s!"viewE {mm}" (memo.viewsE.find? mm) none
    kind := fun mm => ask s!"kind {mm}" (memo.kinds.find? mm) .unknown
    extraRecorded := fun mm => ask s!"extraRecorded {mm}" (memo.extraRecorded.find? mm) none
    extraOlean := fun mm => ask s!"extraOlean {mm}" (memo.extraOleans.find? mm) false
    prefetch := fun _ => pure ()
    importOrder := ask "importOrder" memo.importOrder? #[]
    resolved := ask "resolved" memo.resolved? none
    modsysKernel := fun ms => ask "modsysKernel" ((memo.modsysKernel.find? (·.1 == ms)).map (·.2)) #[]
    toolchainKernel := ask "toolchainKernel" memo.toolchainKernel? none }

/-- `Facts Id` for the replay of a decision through `decidePure` (`FactMemo.factsWith`). -/
def FactMemo.facts (memo : FactMemo) (f : UsageDecide.Facts JobM) (mode : ReplayMode) : UsageDecide.Facts Id :=
  memo.factsWith f mode fun _ => pure ()

/-- The questions the replay of a decision asks that the noted decision did not answer (`FactMemo.factsWith`), in the
order the replay asks them: a replay that decides the same can still have asked one, with a stand-in that happened to
equal the real answer. -/
def FactMemo.unrecorded (memo : FactMemo) (f : UsageDecide.Facts JobM) (mode : ReplayMode) : Array String :=
  let audit : StateM (Array String) UsageDecide.Decision :=
    UsageDecide.decide (memo.factsWith f mode fun q => modify (·.push q))
  (audit.run #[]).2

/-- Whether a build replays each usage decision through `decidePure` (`LAKE_USAGE_DECIDE_REPLAY`, for tests), and how
(`ReplayMode`): `none` if the variable is unset or empty. -/
def decideReplay? : BaseIO (Option ReplayMode) := do
  match ← IO.getEnv "LAKE_USAGE_DECIDE_REPLAY" with
  | none | some "" => return none
  | some "drop-views" => return some .dropViews
  | some "drop-closure-fast" => return some .dropClosureFast
  | some "flip-flat" => return some .flipFlat
  | some "flip-module" => return some .flipModule
  | some "swap-levels" => return some .swapLevels
  | some _ => return some .plain

/--
Decides a stale module from its usage records (`UsageDecide.decide` over `Module.usageFacts`). The records are `files`:
by default the module's own, in its build directory; the usage index's lookup (`Module.restoreFromUsageIndex?`) decides
a cached compile of the module the same way. `log` is the log that a keep would replay (the module's trace's, or the
cache entry's): the key must be of the compile that logged it (`UsekeySidecar.log`), and the `.olean` of the compile
that wrote the key, so that a crash or another build that wrote some of the files never pairs one compile's records with
another's messages or outputs. Every file is read in `hashes`, the module's decision (`ContentHashes`). With `reads?`,
notes what the decision read (`UsageDecide.FactReads`) and the fact whose read threw, if one did (`Facts.noteThrows`).
With `replay? := some mode`, also returns the decision of `decidePure` from the answers the decision's facts gave
(`FactMemo.facts`), with the questions that replay asked that the decision did not answer (`FactMemo.unrecorded`).
With `reads?`, also returns the closure join's view of the decision (`UsageDecide.joinInfo`: the modules that joined
and left a closure that moved), for its record.
Counted in `BuildContext.usageCutoffInFlight` while it runs (`countedInFlight`).
-/
def Module.usageDecision (mod : Module) (presetup : ModulePreSetup)
    (importArts : NameMap ImportArtifacts) (hashes : ContentHashes) (log : Log) (files : UsageFiles := mod.usageFiles)
    (reads? : Option (IO.Ref UsageDecide.FactReads × IO.Ref (Option FailedRead)) := none)
    (replay? : Option ReplayMode := none) :
    JobM (UsageDecide.Decision × Option (UsageDecide.Decision × Array String) × Option UsageDecide.JoinInfo) :=
    countedInFlight do
  let facts ← mod.usageFacts presetup importArts hashes log files
  let memo ← IO.mkRef ({} : FactMemo)
  let asked := if replay?.isSome then facts.memoize memo else facts
  let decision ← match reads? with
    | none => UsageDecide.decide asked
    | some (reads, failed) =>
      let note : (UsageDecide.FactReads → UsageDecide.FactReads) → JobM Unit := fun g => reads.modify g
      UsageDecide.decide ((asked.noteThrows note failed).recording note)
  let replayed? ← replay?.mapM fun mode => do
    let m ← memo.get
    return (UsageDecide.decidePure (m.facts facts mode), m.unrecorded facts mode)
  let join? ← if reads?.isSome then UsageDecide.joinInfo facts else pure none
  return (decision, replayed?, join?)

/--
A usage-cutoff decision record (`LAKE_USAGE_DECISIONS`), one JSON object per line: its format version
(`DecisionRecord.formatVersion`), its module (a name component array), its kind (`DecisionRecord.kinds`) and the kind's
own fields (`Module.usageVerdict`, `Module.recordDecision`, `Module.writeDecisionTerminal`).
-/
public structure DecisionRecord where
  module : Name
  kind : String
  /-- The record's JSON object, its common fields included. -/
  json : Json

/-- The format version of the decision records. Any change to a record's fields bumps it: a reader refuses a record of a
version it does not know, and a record with none (`DecisionRecord.ofJson?`). Version 2 adds the facts `recordedFlat` and
`viewsE` of a module-file decision (`FactReads`). 3 (LINUX-4034) adds the refusal site's `extension`, `tree`, `stop`,
`cause`, `useKind`, `declaration` and `construct`, the attempt's `verdictNs` (monotonic nanoseconds from the verdict's
start to its decision) and the terminal record's `uncovered` (the module's self-check misses per rule, `{}` when
none). 4 adds the refusal site's `recorders` (the body-read recorders that were on, for a `used-body` cause) and
`tables` (the closure's table parts that changed), and the causes `closure-order`, `closure-tables`,
`closure-derived`, `closure-both`, `closure-unrecorded`, `uncomputed`, `used-statement`, `used-unfolding`,
`used-body-read` and `used-body`, and writes the site's `construct` as an array of kind names (name component arrays),
as a kind can hold a comma; no released toolchain wrote 4 with `construct` as one comma-joined string. 5 adds the
refusal site's `query` (the query of a read-tree site, `treeChangeSite`) and `key` (the key switched off, for a
`key-off` or `default-off` cause), and the causes `tree-selection` and `tree-visited` (the part of a read-tree digest
that changed) and `tree-unvouched` (a module whose selected entries are unvouched, which never keeps the read). 6 adds
the closure join (LINUX-4034, the key `closure-join`): the attempt's `keepCause` (`closure-join` for a keep after the
import closure moved, else null) and `join` (`{"joined": [...], "departed": [...]}`, the modules that joined and left a
closure that moved, name component arrays, else null), the rule `closure-join` with the causes `unrecorded`,
`toolchain`, `tables` and `spec-order`, the cause `namespace-presence` of `read-scopes`, `map-entry` of
`read-decl-entry`, and `joined` and `departed` of `resolved-changed`. -/
public def DecisionRecord.formatVersion : Nat := 6

/-- The kinds of decision record. -/
public def DecisionRecord.kinds : Array String := #["attempt", "noVerdict", "keepRejected", "mode", "terminal"]

/-- The JSON object of a decision record of `module` and `kind` with the kind's `fields`, at the current format
version. -/
public def DecisionRecord.render (module : Name) (kind : String) (fields : List (String × Json)) : Json :=
  Json.mkObj <| ("version", toJson formatVersion) :: ("module", ModuleUsage.nameToJson module) ::
    ("kind", toJson kind) :: fields

/-- Reads a decision record: refuses one with no `version`, or a version other than `formatVersion`, and one of an
unknown kind. -/
public def DecisionRecord.ofJson? (j : Json) : Except String DecisionRecord := do
  let .ok v := j.getObjVal? "version" | throw "a decision record without a version"
  let v ← fromJson? (α := Nat) v
  unless v == formatVersion do throw s!"a decision record of format version {v}, not {formatVersion}"
  let module := (← fromJson? (α := SidecarName) (← j.getObjVal? "module")).name
  let kind ← j.getObjValAs? String "kind"
  unless kinds.contains kind do throw s!"a decision record of unknown kind {kind}"
  return {module, kind, json := j}

/-- Writes `j` as one line of the build's decision records. -/
public def DecisionSink.write (s : DecisionSink) (j : Json) : BaseIO Unit :=
  s.handle.atomically do
    let h ← get
    discard <| (do h.putStrLn j.compress; h.flush : IO Unit).toBaseIO

/-- Writes a decision record of `mod`, of kind `kind`, with `fields`, if the build writes decision records
(`LAKE_USAGE_DECISIONS`, `BuildContext.decisionSink?`), at the current format version (`DecisionRecord.render`). -/
public def Module.recordDecision (mod : Module) (kind : String) (fields : List (String × Json) := []) : JobM Unit := do
  let some s := (← getBuildContext).decisionSink? | return
  s.write (DecisionRecord.render mod.name kind fields)

/-- Updates what the decision records note of `mod`'s job (`DecisionProgress`), if the build writes them. -/
public def Module.noteDecisionProgress (mod : Module) (f : DecisionProgress → DecisionProgress) : JobM Unit := do
  let some s := (← getBuildContext).decisionSink? | return
  s.progress.atomically (modify fun m => m.insert mod.name (f ((m.find? mod.name).getD {})))

/-- Notes `kind` as the result of `mod`'s job so far: the job's end writes the last one noted as its terminal record.
With `keepArchive`, an `archiveUnpack` noted before stays, so that replaying an unpacked archive's trace leaves the
archive as the outputs' source. -/
public def Module.noteTerminal (mod : Module) (kind : String) (candidate? : Option String := none)
    (keepArchive := false) : JobM Unit :=
  mod.noteDecisionProgress fun p =>
    if keepArchive && p.terminal?.any (·.kind == "archiveUnpack") then p
    else {p with terminal? := some {kind, candidate?}}

/-- The candidate of a decision as its record names it: the module's own outputs (`trace`), or a usage index entry. -/
public def decisionCandidateJson (entry? : Option String) : Json :=
  match entry? with
  | none => Json.mkObj [("kind", toJson "trace")]
  | some e => Json.mkObj [("kind", toJson "index"), ("entry", toJson e)]

/-- Checks all recorded imported reads and logs the verdict, including every compile reason,
under LAKE_USAGE_CUTOFF_TRACE with verbose output. With decision records on (`LAKE_USAGE_DECISIONS`), writes the
attempt: its candidate (`entry?`: the module's own outputs, or the usage index entry), its decision, the site and reason
of a refusal, and the facts it read (`UsageDecide.FactReads`). A decision whose read throws is written too, as a
compile at a `read-error` site that names the fact whose read threw (`Facts.noteThrows`; none if the read was not one of
the facts) and the module it was read for, with that fact `error`; the exception then goes on as before (the usage
index's lookup compiles, and the module's own decision fails the job). With `LAKE_USAGE_DECIDE_REPLAY`
(`decideReplay?`), logs whether `decidePure`, from the same answers, decides the same and asks no question the
decision did not answer (`usage decide replay: M: same`), or logs an error with both decisions and those questions;
with `LAKE_USAGE_DECIDE_EAGER` (`decideEager?`), the same for `decidePure` on facts read eagerly from the same files
(`Module.eagerFacts`), with the build's memoization (`usage decide eager: M: same`) and without it (`usage decide
eagerbare: M: same`). -/
public def Module.usageVerdict (mod : Module) (presetup : ModulePreSetup)
    (importArts : NameMap ImportArtifacts) (hashes : ContentHashes) (log : Log) (files : UsageFiles := mod.usageFiles)
    (entry? : Option String := none) : JobM UsageVerdict := do
  let recording := (← getBuildContext).decisionSink?.isSome
  let reads ← IO.mkRef ({} : UsageDecide.FactReads)
  let failed ← IO.mkRef (none : Option FailedRead)
  -- the verdict's time, from its start to its decision, on the monotonic clock (`verdictNs`)
  let start ← IO.monoNanosNow
  let attempt (cls : String) (site reason : Json) (join? : Option UsageDecide.JoinInfo) : JobM Unit := do
    let ns := (← IO.monoNanosNow) - start
    let names (xs : Array Name) : Json := .arr (xs.map ModuleUsage.nameToJson)
    -- the closure join (LINUX-4034): why a keep was made, and the modules that joined and left a closure that moved
    let keepCause : Json := if cls == "keep" && join?.isSome then toJson "closure-join" else .null
    let joinJson : Json := match join? with
      | some j => Json.mkObj [("joined", names j.joined), ("departed", names j.departed)]
      | none => .null
    mod.recordDecision "attempt" [("candidate", decisionCandidateJson entry?), ("decision", toJson cls),
      ("site", site), ("reason", reason), ("facts", (← reads.get).toJson), ("verdictNs", toJson ns),
      ("keepCause", keepCause), ("join", joinJson)]
  let replay? ← decideReplay?
  let eagerMode? ← decideEager?
  if eagerMode? == some .poisonCache then poisonUsekeyParse files.usekey
  let (decision, replayed?, join?) ← id do
    try
      mod.usageDecision presetup importArts hashes log files
        (reads? := if recording then some (reads, failed) else none) (replay? := replay?)
    catch e =>
      if recording then
        let failed? ← failed.get
        let site : UsageDecide.RefusalSite :=
          {rule := "read-error", check? := failed?.map (·.1), module? := some ((failed?.bind (·.2)).getD mod.name)}
        let what := match failed? with
          | some (fact, _) => s!"its fact {fact}"
          | none => "its facts"
        attempt "compile" (toJson site) (toJson s!"reading {what} failed") none
      throw e
  if recording then
    match decision with
    | .keep => attempt "keep" .null .null join?
    | .compile site reason => attempt "compile" (toJson site) (toJson reason) join?
  let text : UsageDecide.Decision → String
    | .keep => "keep"
    | .compile site reason => s!"compile at {site.rule}: {reason}"
  if let some (again, unrecorded) := replayed? then
    if again == decision && unrecorded.isEmpty then logInfo s!"usage decide replay: {mod.name}: same"
    else
      logError s!"usage decide replay: {mod.name}: differs: Lake {text decision}; decidePure {text again}; \
        unrecorded questions {unrecorded.toList}"
  if let some mode := eagerMode? then
    let eager? ← id do
      try some <$> mod.eagerFacts presetup importArts log files mode
      catch _ => pure none
    match eager? with
    | some eager =>
      -- with the build's memoization, as Lake's decision has it, and without it. The seal reach map holds for the
      -- build's edges only: the modes that change the eager reader's edges walk them without it
      let ctx ← getBuildContext
      let reach? ← if mode == .dropImportAll || mode == .buck then pure none
        else some <$> ctx.sealReach.atomically get
      let index := (← ctx.kernelProviders.atomically get).index
      let withMemo := UsageDecide.decidePure {eager with sealReach? := reach?, toolchainIndex? := some index}
      let bare := UsageDecide.decidePure eager
      for (check, again) in [("eager", withMemo), ("eagerbare", bare)] do
        if again == decision then logInfo s!"usage decide {check}: {mod.name}: same"
        else logError s!"usage decide {check}: {mod.name}: differs: Lake {text decision}; eager {text again}"
    | none =>
      for check in ["eager", "eagerbare"] do
        logError s!"usage decide {check}: {mod.name}: differs: the eager read of its facts failed"
  let verdict := match decision with
    | .keep => UsageVerdict.upToDate
    | .compile _ reason => .compile reason
  if ← logsUsageCutoffRecords then
    let result := match verdict with
      | .compile reason => s!"compile: {reason}"
      | .upToDate => "upToDate"
    logVerbose s!"usage cutoff: decision {mod.name}: {result}"
  return verdict

end Lake
