/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Job.Monad
public import Lake.Build.Infos
public import Lean.Util.ModuleUsage.Basic
public import Std.Data.HashSet
public import Lake.Build.UsagePack
import Lean.Util.ModuleUsage
import Lake.Config.Monad
import Lake.Build.RemoteExec

/-!
# Usage cutoff

The checks by which Lake skips compiling a module whose trace is stale but whose used declarations kept their
meaning (`Module.usageVerdict`), and the `.usekey` Lake makes after a compile from the part of it the compile wrote
(`Module.acceptUsekey`, `UsekeyPart`), which binds the `.usage` Lean wrote (`Lean.ModuleUsage.writeUsage`) to the
module's `.olean` and inputs.
-/

open System Lean

namespace Lake

/-- A module of a compile's import closure as the compile loaded it, from its `.usage` (`closureFlat`,
`Lean.ModuleUsage.writeUsage`): its effective import (`Lean.EffectiveImport`), the digest of its header's imports
(`Lean.ModuleUsage.importsDigest`) and the digest of its compiler tables as the compile computed it, `none` where it
had none. -/
public structure FlatRow where
  module : Name
  isExported : Bool
  importAll : Bool
  hasData : Bool
  irPhases : Nat
  hasIR : Bool
  imports? : Option ModuleUsage.Digest
  table? : Option ModuleUsage.Digest

/-- The fields of a module's `.usage` its importers read at one level: the private level (the `.usage`'s own fields)
or, for a `module` file, the exported level (its `exported` object). -/
public structure ImporterView extends ModuleUsage.OwnReadDigests where
  moduleDigest : ModuleUsage.Digest
  closure : ModuleUsage.Digest
  /-- The digest of the module's header imports (`Lean.ModuleUsage.importsDigest`). -/
  imports : ModuleUsage.Digest
  own : NameMap ModuleUsage.Digest
  providesDigest : ModuleUsage.Digest
  provides : Array Name × Array Name
  indirect : Array Name
  specKeys : Array (ModuleUsage.Digest × Name)
  /-- The digest of the module's compiler-table record at this level (`Lean.ModuleUsage.TableRecord.digest`). -/
  table : ModuleUsage.Digest
  /-- The readers past the seal that the module's compile named (`UsageSidecar.sealedReads`), and whether its record lists
  every read (`UsageSidecar.sealedReadsComplete`): facts of the compile, the same at every level. A view made without
  them names none and is incomplete, so an importer fails closed (`sealedReadsReason?`). -/
  sealedReads : Array Name := #[]
  sealedReadsComplete : Bool := false
  /-- Why the compile's recorder heap was not reserved (`UsageSidecar.recorderHeapFailure`), a fact of the compile at
  every level: an importer then fails closed and names it (`sealedReadsReason?`). -/
  recorderHeapFailure : Option String := none
  /-- The module's closure parts (`UsageSidecar.closureParts`), if the view gives them (LINUX-4034): the private view
  does, a `module` file's exported view does not. -/
  closureParts? : Option (ModuleUsage.Digest × Array ModuleUsage.Digest) := none
  /-- The parts of each own constant (`UsageSidecar.ownParts`), empty if the view gives none (LINUX-4034). -/
  ownParts : NameMap ModuleUsage.Digest := {}

/-- The parts of a module's `.usage` sidecar (written by Lean next to its `.olean`) that Lake checks. -/
public structure UsageSidecar extends ModuleUsage.OwnReadDigests where
  noskip : Bool
  /-- Why the compile's recorder heap was not reserved (`Lean.ModuleUsage.writeUsage`'s `recorderHeapFailure`):
  `"recorder heap not reserved: <errno>"`, with `noskip` set; `none` when it was. -/
  recorderHeapFailure : Option String := none
  moduleDigest : ModuleUsage.Digest
  /-- A digest of the module's import closure (`Lean.ModuleUsage.closureDigest`), which only the `.usage` records: no
  `.olean` carries it, so an `.olean` does not record other modules' tables. -/
  closure : ModuleUsage.Digest
  /-- The closure's parts (LINUX-4034): the digest of its modules' order alone, and, apart from the order, one digest
  per table part (`Lean.ModuleUsage.tableParts`), so that a decision can tell which changed. -/
  closureParts : ModuleUsage.Digest × Array ModuleUsage.Digest
  /-- Each direct import's closure parts as the compile computed them (`closureParts`), so that a decision can tell
  whether an import's order or which of its tables changed. -/
  importedClosureParts : NameMap (ModuleUsage.Digest × Array ModuleUsage.Digest)
  /-- The imported modules whose `.olean` carried digests when Lean compiled the module, each with the digest of the
  names it provided to the resolver then (`Lean.ModuleUsage.digestedModules`), sorted by `Name.quickLt`. -/
  digested : Array (Name × ModuleUsage.Digest)
  /-- Each direct import's `closure` as the compile computed it from the `.olean` files it imported
  (`Lean.ModuleUsage.importClosures`). -/
  importedClosures : NameMap ModuleUsage.Digest
  /-- Each `extra` module's `moduleDigest` as the compile imported it. -/
  importedDigests : NameMap ModuleUsage.Digest
  own : NameMap ModuleUsage.Digest
  /-- The parts of each own constant (`Lean.ModuleUsage.constParts`: statement, unfolding status), for those that have
  them (LINUX-4034). -/
  ownParts : NameMap ModuleUsage.Digest
  used : Array (Name × Array (Name × ModuleUsage.Digest))
  /-- The parts of each used constant as the compile saw it, in `used`'s order; zero for one without parts. -/
  usedParts : Array (Array ModuleUsage.Digest)
  /-- The imported constants whose body a body-read recorder saw the compile read, by module (today the kernel's
  delta unfolds, as the `.bodyreads` sidecar lists them). -/
  usedBodyReads : Array (Name × Array Name)
  /-- The body-read recorders that were on for the compile (`kernel`; none when its records may miss reads). -/
  usedBodyRecorders : Array String
  extra : Array Name
  /-- The digest of the bytes of the module's `.resolved` sidecar (`Lean.ModuleUsage.encodeResolved`), which records
  every name whose defining module the compile looked up, used or referred to, grouped by the module the resolver
  mapped it to, each with the kinds under which that module provided it (`readResolvedSidecar`). -/
  resolvedDigest : ModuleUsage.Digest
  /-- Whether the compile read the resolver's whole map (`Lean.allResolved`). -/
  resolvedAll : Bool
  /-- The readers past the seal that the compile named (`Lean.ModuleUsage.sealedReadsOf`): a module with any is never
  kept, nor is any importer of it (`UsageDecide.decide`). -/
  sealedReads : Array Name
  /-- Whether `sealedReads` is complete: false if the compile reused commands of an `--incr-load` snapshot or recorded
  no imported reads, so that the raw sets may miss a read. An importer of such a module is compiled. -/
  sealedReadsComplete : Bool
  /-- The digest of the names the module provides to the resolver and of `indirect`
  (`Lean.ModuleUsage.providesDigestOf`). -/
  providesDigest : ModuleUsage.Digest
  /-- The module's kernel constants and compiled names, each sorted (`Lean.ModuleUsage.ownProvides`). -/
  provides : Array Name × Array Name
  /-- The imported declarations the module gives a non-local attribute, sorted (`Lean.ModuleUsage.ownIndirect`). -/
  indirect : Array Name
  /-- The specialization-cache keys the module created, each with the specialization of its last entry for the
  key (`Lean.ModuleUsage.specKeysOf`). -/
  specKeys : Array (ModuleUsage.Digest × Name)
  /-- For each key the module looked up in the specialization cache, the digest of its providers in the closure
  (`Lean.ModuleUsage.specProviders`). -/
  specLookups : Array (ModuleUsage.Digest × ModuleUsage.Digest)
  found : Array (Name × Name × ModuleUsage.Digest)
  foundAll : Option ModuleUsage.Digest
  readDecls : Array (Name × Name × Name × ModuleUsage.Digest)
  readModules : Array (Name × Name × ModuleUsage.Digest)
  readScopes : Array (Name × Name × ModuleUsage.Digest)
  readStates : Array (Name × ModuleUsage.Digest)
  readInstances : Array (Name × ModuleUsage.Digest)
  readHeaders : Array (Name × ModuleUsage.Digest)
  /-- The digest of the module's header imports (`Lean.ModuleUsage.importsDigest`). -/
  imports : ModuleUsage.Digest
  /-- The digest of the module's compiler-table record at the private level. -/
  table : ModuleUsage.Digest
  /-- Each module the compile loaded, in load order (`FlatRow`). -/
  closureFlat : Array FlatRow
  /-- A `module` file's view for importers that load its exported level only. -/
  exported? : Option ImporterView
  /-- The reads of the `module` files the compile loaded with `import all`, again against their exported view
  (`Lean.ModuleUsage.exportedReads`): used constants, by-name reads, declaration-keyed, module and header reads. -/
  usedE : Array (Name × Array (Name × ModuleUsage.Digest))
  foundE : Array (Name × Name × ModuleUsage.Digest)
  readDeclsE : Array (Name × Name × Name × ModuleUsage.Digest)
  readModulesE : Array (Name × Name × ModuleUsage.Digest)
  readHeadersE : Array (Name × ModuleUsage.Digest)
  /-- Each `module` file the compile loaded with `import all`, with the provides digest of its exported view then
  (`Lean.ModuleUsage.exportedReads`): a presence query in its public scope depends on its exported names. -/
  digestedE : Array (Name × ModuleUsage.Digest)
  /-- Each trie of each indexed extension the module read by key (`Lean.ModuleUsage.TreeRead`): the closure digest a
  whole read records, the digest of the trie's entries the module's queries select
  (`Lean.ModuleUsage.treeSelectionDigest`), and the visited nodes the toolchain's own entries fix. -/
  readTrees : Array ModuleUsage.TreeRead
  /-- The module's queries of the indexed extensions, per trie (`Lean.ModuleUsage.TreeQueries`). -/
  treeQueries : ModuleUsage.TreeQueries
  /-- The usage writer's self-check misses (`Lean.ModuleUsage.TreeUncovered`); each extension so listed is a whole
  read (`readStates`). -/
  uncovered : Array ModuleUsage.TreeUncovered
  /-- Each indexed extension the module read whole, with why (`Lean.ModuleUsage.WholeCause`). -/
  treeWhole : Array (Name × ModuleUsage.WholeCause)
  /-- Each simproc of a library that ran in a keyed simp call (`[simproc, module]`, sorted by `Name.cmp` of the
  simproc), which a decision of the cause `library-simproc` names. -/
  librarySimprocs : Array (Name × Name) := #[]
  /-- Why each extra module was used (`[module, kind, declaration]`: kind `machinery`, `declaration`, `indirect` or
  `compiler-code`; the declaration anonymous unless the use was for one declaration's data). -/
  extraUses : Array (Name × String × Name)
  /-- The construct that made each whole read (`[read, module, construct]`: read `resolved-all` or `header`, the module
  of a header read, the syntax kind of the elaborating command or term). -/
  wholeConstructs : Array (String × Option Name × Name)

/--
A name in a usage sidecar, as `Lean.ModuleUsage.nameToJson` writes it: the JSON array of its
components, root first, each a string or a number. Unlike `toJson Name`, this round-trips
macro-scoped names.
-/
structure SidecarName where
  name : Name

instance : FromJson SidecarName where
  fromJson? j := do
    let n ← (← j.getArr?).foldlM (init := Name.anonymous) fun p c => do
      match c with
      | .str s => return Name.mkStr p s
      | .num _ => return Name.mkNum p (← fromJson? c)
      | _ => throw s!"expected a name component, got {c.compress}"
    return ⟨n⟩

/-- The names of one sidecar parse (`intern`), keyed by themselves. -/
abbrev NameIntern := StateM (Std.HashMap Name Name)

/-- The name of this parse that equals `n`: made from `n`'s components on top of the parse's name for `n`'s prefix the
first time, so equal names and the prefixes they share are one object each. -/
partial def intern : Name → NameIntern Name
  | .anonymous => return .anonymous
  | n@(.str p s) => do
    if let some m := (← get)[n]? then return m
    let m := Name.mkStr (← intern p) s
    modify (·.insert m m)
    return m
  | n@(.num p k) => do
    if let some m := (← get)[n]? then return m
    let m := Name.mkNum (← intern p) k
    modify (·.insert m m)
    return m

/-- Reads a JSON array of `[name, digest, digest]` triples into a map. -/
def nameDigestPairs (j : Json) : Except String (NameMap (ModuleUsage.Digest × ModuleUsage.Digest)) := do
  (← j.getArr?).foldlM (init := {}) fun m e => do
    let #[n, a, b] ← e.getArr? | throw s!"expected a triple, got {e.compress}"
    return m.insert (← fromJson? (α := SidecarName) n).name (← fromJson? a, ← fromJson? b)

/-- Reads a JSON array of names. -/
def namesOfJson (j : Json) : Except String (Array Name) :=
  return (← fromJson? (α := Array SidecarName) j).map (·.name)

/-- Reads a module's `provides`: a JSON pair of name arrays. -/
def providesOfJson (j : Json) : Except String (Array Name × Array Name) := do
  let #[k, e] ← j.getArr? | throw s!"expected a pair of name arrays, got {j.compress}"
  return (← namesOfJson k, ← namesOfJson e)

/-- Flat rows keep all key names before the final digest in v15/v17. -/
def twoNameDigestRows (j : Json) : Except String (Array (Name × Name × ModuleUsage.Digest)) := do
  (← j.getArr?).mapM fun row => do
    let #[a, b, d] ← row.getArr? | throw s!"expected two names and a digest, got {row.compress}"
    return ((← fromJson? (α := SidecarName) a).name,
      (← fromJson? (α := SidecarName) b).name, ← fromJson? d)

def threeNameDigestRows (j : Json) : Except String (Array (Name × Name × Name × ModuleUsage.Digest)) := do
  (← j.getArr?).mapM fun row => do
    let #[a, b, c, d] ← row.getArr? | throw s!"expected three names and a digest, got {row.compress}"
    return ((← fromJson? (α := SidecarName) a).name, (← fromJson? (α := SidecarName) b).name,
      (← fromJson? (α := SidecarName) c).name, ← fromJson? d)

def nameDigestRows (j : Json) : Except String (Array (Name × ModuleUsage.Digest)) :=
  return (← fromJson? (α := Array (SidecarName × ModuleUsage.Digest)) j).map fun (n, d) => (n.name, d)

/-- Reads `extTrees`: per indexed extension, `[extension, kind, entries]` (`Lean.ModuleUsage.treeExportJsonInto`). -/
def treeExportsOfJson (j : Json) : Except String (Array ModuleUsage.TreeExport) := do
  (← j.getArr?).mapM fun row => do
    let #[e, k, es] ← row.getArr? | throw s!"expected an extension's index entries, got {row.compress}"
    let some kind := ModuleUsage.TreeKind.ofNat? (← k.getNat?) | throw s!"unknown index kind {k.compress}"
    return { ext := (← fromJson? (α := SidecarName) e).name, kind
             entries := ← (← es.getArr?).mapM ModuleUsage.TreeEntry.ofJson? }

/-- Reads `readTrees` (`Lean.ModuleUsage.treeReadJsonInto` rows). -/
def readTreesOfJson (j : Json) : Except String (Array ModuleUsage.TreeRead) := do
  (← j.getArr?).mapM ModuleUsage.TreeRead.ofJson?

def readDigestsOfJson (j : Json) : Except String ModuleUsage.OwnReadDigests := do
  let extDecls ← twoNameDigestRows (← j.getObjVal? "extDecls")
  let extInsts ← nameDigestRows (← j.getObjVal? "extInsts")
  let extMods ← nameDigestRows (← j.getObjVal? "extMods")
  let extScopes ← twoNameDigestRows (← j.getObjVal? "extScopes")
  let extTrees ← treeExportsOfJson (← j.getObjVal? "extTrees")
  let ownTheorems ← nameDigestRows (← j.getObjVal? "ownTheorems")
  let headerDigest ← j.getObjValAs? ModuleUsage.Digest "headerDigest"
  return { extDecls, extInsts, extMods, extScopes, extTrees, ownTheorems, headerDigest }

def internReadDigests (d : ModuleUsage.OwnReadDigests) : NameIntern ModuleUsage.OwnReadDigests := do
  return {
    headerDigest := d.headerDigest
    extDecls := ← d.extDecls.mapM fun (e, n, d) => return (← intern e, ← intern n, d)
    extInsts := ← d.extInsts.mapM fun (n, d) => return (← intern n, d)
    extMods := ← d.extMods.mapM fun (e, d) => return (← intern e, d)
    extScopes := ← d.extScopes.mapM fun (e, n, d) => return (← intern e, ← intern n, d)
    extTrees := ← d.extTrees.mapM fun x => return { x with ext := ← intern x.ext }
    ownTheorems := ← d.ownTheorems.mapM fun (n, d) => return (← intern n, d)
  }

def twoNameDigestJson (rows : Array (Name × Name × ModuleUsage.Digest)) : Json :=
  .arr <| rows.map fun (a, b, d) => .arr #[ModuleUsage.nameToJson a, ModuleUsage.nameToJson b, toJson d]

def nameDigestJson (rows : Array (Name × ModuleUsage.Digest)) : Json :=
  .arr <| rows.map fun (n, d) => .arr #[ModuleUsage.nameToJson n, toJson d]

/--
A kind of usage-cutoff record that `parseUsageSidecar` reads: whether a record of it holds no key but those this Lake
reads, in its nested objects too. A record with another key is unknown, as one of another format version is, so that
a record of a writer that added a kind of read without a new version is never read without that read.
-/
class UsageRecordKeys (α : Type) where
  known : Json → Bool

/-- Whether a JSON value, if it is an object, holds no key but `keys`; a record that is not one fails its parse
instead. -/
def onlyKeys (keys : Array String) : Json → Bool
  | .obj kvs => kvs.all fun k _ => keys.contains k
  | _ => true

/-- The keys of a `.usage` (`Lean.ModuleUsage.writeUsage`, `UsageLayout.decode?`), each of which `FromJson UsageSidecar`
reads, or `parseUsageSidecar` (`version`). -/
def usageKeys : Array String := #["closure", "closureFlat", "closureParts", "digested", "digestedE", "exported",
  "extDecls", "extInsts", "extMods", "extScopes", "extTrees", "extra", "extraUses", "found", "foundAll", "foundE",
  "headerDigest", "importedClosureParts", "importedClosures", "importedDigests", "imports", "indirect",
  "librarySimprocs", "moduleDigest",
  "noskip", "own", "ownParts", "ownTheorems", "provides", "providesDigest", "readDecls", "readDeclsE", "readHeaders",
  "readHeadersE", "readInstances", "readModules", "readModulesE", "readScopes", "readStates", "readTrees",
  "recorderHeapFailure", "resolvedAll", "resolvedDigest", "sealedReads", "sealedReadsComplete", "specKeys",
  "specLookups", "table", "treeQueries", "treeWhole", "uncovered", "used", "usedBodyReads", "usedBodyRecorders", "usedE",
  "usedParts", "version", "wholeConstructs"]

/-- The keys of a `module` file's `exported` object in its `.usage` (`Lean.ModuleUsage.writeUsage`): those
`importerViewOfJson` reads, and `importedClosures`, which the writer leaves empty there. -/
def exportedKeys : Array String := #["closure", "extDecls", "extInsts", "extMods", "extScopes", "extTrees",
  "headerDigest", "importedClosures", "imports", "indirect", "moduleDigest", "own", "ownTheorems", "provides",
  "providesDigest", "specKeys", "table"]

/-- Reads a `.usage`'s `closureFlat`: rows `[name, isExported, importAll, hasData, irPhases, hasIR, imports, table]`,
the two digests `null` where the compile had none. -/
def flatRowsOfJson (j : Json) : Except String (Array FlatRow) := do
  (← j.getArr?).mapM fun row => do
    let #[m, e, a, d, p, r, i, t] ← row.getArr? | throw s!"expected a closure row, got {row.compress}"
    return {
      module := (← fromJson? (α := SidecarName) m).name
      isExported := ← fromJson? e, importAll := ← fromJson? a, hasData := ← fromJson? d
      irPhases := ← fromJson? p, hasIR := ← fromJson? r
      imports? := ← fromJson? i, table? := ← fromJson? t }

/-- The digest of a `.usage`'s compiler-table record (`{"digest": D, "digests": [...]}`). -/
def tableDigestOfJson (j : Json) : Except String ModuleUsage.Digest :=
  j.getObjValAs? ModuleUsage.Digest "digest"

/-- Reads an `ImporterView` from the fields of a `.usage` (the private view) or of its `exported` object. -/
def importerViewOfJson (j : Json) : Except String ImporterView := do
  let own ← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "own"
  let specKeys ← j.getObjValAs? (Array (ModuleUsage.Digest × SidecarName)) "specKeys"
  return {
    toOwnReadDigests := ← readDigestsOfJson j
    moduleDigest := ← j.getObjValAs? ModuleUsage.Digest "moduleDigest"
    closure := ← j.getObjValAs? ModuleUsage.Digest "closure"
    imports := ← j.getObjValAs? ModuleUsage.Digest "imports"
    own := own.foldl (init := {}) fun m (n, d) => m.insert n.name d
    providesDigest := ← j.getObjValAs? ModuleUsage.Digest "providesDigest"
    provides := ← providesOfJson (← j.getObjVal? "provides")
    indirect := ← namesOfJson (← j.getObjVal? "indirect")
    specKeys := specKeys.map fun (d, n) => (d, n.name)
    table := ← tableDigestOfJson (← j.getObjVal? "table")
  }

/-- Reads rows `[module, [[constant, digest], ...]]`, as `used` and `usedE`. -/
def usedRowsOfJson (j : Json) : Except String (Array (Name × Array (Name × ModuleUsage.Digest))) := do
  let rows ← fromJson? (α := Array (SidecarName × Array (SidecarName × ModuleUsage.Digest))) j
  return rows.map fun (m, cs) => (m.name, cs.map fun (c, d) => (c.name, d))
/-- The parts of each own constant by name, from the names of `own` in file order and the parts in the same order
(`ownParts`); a zero part (a compiler-only name) and a missing one are left out. -/
def partsMap (names : Array Name) (parts : Array ModuleUsage.Digest) : NameMap ModuleUsage.Digest :=
  names.zip parts |>.foldl (init := {}) fun m (n, p) => if p.hi == 0 && p.lo == 0 then m else m.insert n p

/-- Parses the fields of a `.usage` that Lake checks from its JSON tree (`UsageSidecar.parse?` reads the bytes). -/
public def UsageSidecar.ofJson? (j : Json) : Except String UsageSidecar := do
    let own ← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "own"
    let ownParts ← j.getObjValAs? (Array ModuleUsage.Digest) "ownParts"
    let extra ← j.getObjValAs? (Array (SidecarName × Bool)) "extra"
    let specKeys ← j.getObjValAs? (Array (ModuleUsage.Digest × SidecarName)) "specKeys"
    return {
      toOwnReadDigests := ← readDigestsOfJson j
      found := ← twoNameDigestRows (← j.getObjVal? "found")
      foundAll := ← j.getObjValAs? (Option ModuleUsage.Digest) "foundAll"
      readDecls := ← threeNameDigestRows (← j.getObjVal? "readDecls")
      readHeaders := ← nameDigestRows (← j.getObjVal? "readHeaders")
      readModules := ← twoNameDigestRows (← j.getObjVal? "readModules")
      readScopes := ← twoNameDigestRows (← j.getObjVal? "readScopes")
      readStates := ← nameDigestRows (← j.getObjVal? "readStates")
      readInstances := ← nameDigestRows (← j.getObjVal? "readInstances")
      readTrees := ← readTreesOfJson (← j.getObjVal? "readTrees")
      treeQueries := ← ModuleUsage.TreeQueries.ofJson? (← j.getObjVal? "treeQueries")
      uncovered := ← (← j.getObjValAs? (Array Json) "uncovered").mapM ModuleUsage.TreeUncovered.ofJson?
      treeWhole := ← (← j.getObjValAs? (Array Json) "treeWhole").mapM ModuleUsage.treeWholeOfJson?
      librarySimprocs := (← j.getObjValAs? (Array (SidecarName × SidecarName)) "librarySimprocs").map
        fun (n, m) => (n.name, m.name)
      extraUses := ← (← j.getObjValAs? (Array Json) "extraUses").mapM fun r => do
        let #[m, k, d] ← r.getArr? | throw s!"expected an extra use, got {r.compress}"
        return ((← fromJson? (α := SidecarName) m).name, ← k.getStr?, (← fromJson? (α := SidecarName) d).name)
      wholeConstructs := ← (← j.getObjValAs? (Array Json) "wholeConstructs").mapM fun r => do
        let #[w, m, k] ← r.getArr? | throw s!"expected a whole read's construct, got {r.compress}"
        let m? ← match m with
          | .null => pure none
          | m => some <$> (·.name) <$> fromJson? (α := SidecarName) m
        return (← w.getStr?, m?, (← fromJson? (α := SidecarName) k).name)
      noskip := ← j.getObjValAs? Bool "noskip"
      recorderHeapFailure := ← j.getObjValAs? (Option String) "recorderHeapFailure"
      moduleDigest := ← j.getObjValAs? ModuleUsage.Digest "moduleDigest"
      closure := ← j.getObjValAs? ModuleUsage.Digest "closure"
      closureParts := ← j.getObjValAs? (ModuleUsage.Digest × Array ModuleUsage.Digest) "closureParts"
      importedClosureParts := ← (← j.getObjValAs? (Array Json) "importedClosureParts").foldlM (init := {}) fun m r => do
        let #[n, o, t] ← r.getArr? | throw s!"expected an import's closure parts, got {r.compress}"
        return m.insert (← fromJson? (α := SidecarName) n).name (← fromJson? o, ← fromJson? t)
      digested := (← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "digested").map fun (n, d) => (n.name, d)
      digestedE := (← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "digestedE").map fun (n, d) => (n.name, d)
      importedClosures := (← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "importedClosures").foldl
        (init := {}) fun m (n, d) => m.insert n.name d
      importedDigests := (← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "importedDigests").foldl
        (init := {}) fun m (n, d) => m.insert n.name d
      own := own.foldl (init := {}) fun m (n, d) => m.insert n.name d
      ownParts := partsMap (own.map (·.1.name)) ownParts
      used := ← usedRowsOfJson (← j.getObjVal? "used")
      usedParts := ← j.getObjValAs? (Array (Array ModuleUsage.Digest)) "usedParts"
      usedBodyReads := (← j.getObjValAs? (Array (SidecarName × Array SidecarName)) "usedBodyReads").map
        fun (m, cs) => (m.name, cs.map (·.name))
      usedBodyRecorders := ← j.getObjValAs? (Array String) "usedBodyRecorders"
      extra := extra.map (·.1.name)
      resolvedDigest := ← j.getObjValAs? ModuleUsage.Digest "resolvedDigest"
      resolvedAll := ← j.getObjValAs? Bool "resolvedAll"
      sealedReads := ← namesOfJson (← j.getObjVal? "sealedReads")
      sealedReadsComplete := ← j.getObjValAs? Bool "sealedReadsComplete"
      providesDigest := ← j.getObjValAs? ModuleUsage.Digest "providesDigest"
      provides := ← providesOfJson (← j.getObjVal? "provides")
      indirect := ← namesOfJson (← j.getObjVal? "indirect")
      specKeys := specKeys.map fun (d, n) => (d, n.name)
      specLookups := ← j.getObjValAs? (Array (ModuleUsage.Digest × ModuleUsage.Digest)) "specLookups"
      imports := ← j.getObjValAs? ModuleUsage.Digest "imports"
      table := ← tableDigestOfJson (← j.getObjVal? "table")
      closureFlat := ← flatRowsOfJson (← j.getObjVal? "closureFlat")
      -- the compile's readers past the seal, which the `exported` object does not repeat
      exported? := ← match j.getObjVal? "exported" with
        | .ok e => do
          let v ← importerViewOfJson e
          let sealedReads ← namesOfJson (← j.getObjVal? "sealedReads")
          let sealedReadsComplete ← j.getObjValAs? Bool "sealedReadsComplete"
          let recorderHeapFailure ← j.getObjValAs? (Option String) "recorderHeapFailure"
          pure (some {v with sealedReads, sealedReadsComplete, recorderHeapFailure})
        | .error _ => pure none
      usedE := ← usedRowsOfJson (← j.getObjVal? "usedE")
      foundE := ← twoNameDigestRows (← j.getObjVal? "foundE")
      readDeclsE := ← threeNameDigestRows (← j.getObjVal? "readDeclsE")
      readModulesE := ← twoNameDigestRows (← j.getObjVal? "readModulesE")
      readHeadersE := ← nameDigestRows (← j.getObjVal? "readHeadersE")
    }

public instance : FromJson UsageSidecar := ⟨UsageSidecar.ofJson?⟩

instance : UsageRecordKeys UsageSidecar where
  known j := onlyKeys usageKeys j && (j.getObjVal? "exported").toOption.all (onlyKeys exportedKeys)

/-!
A reader of the bytes `Lean.ModuleUsage.writeUsage` writes: the JSON text of the fields in its order (keys sorted), with
no whitespace, each name a JSON array of its components (`nameJsonInto`), each number as `toString` writes it, and each
string without an escape. It reads them without the JSON tree of `Json.parse`; `UsageSidecar.parse?` reads every other
text with `Json.parse`.
-/
namespace UsageLayout

/-- The byte of `b` at `i`, or `0` past its end: no byte the layout reads as such is `0`. -/
@[inline] def byteAt (b : ByteArray) (i : Nat) : UInt8 := if h : i < b.size then b[i] else 0

/-- The position after the bytes of `lit` at `i` in `b`, if `b` holds them there. -/
def lit? (b : ByteArray) (i : Nat) (lit : ByteArray) : Option Nat :=
  go 0
where
  go (k : Nat) : Option Nat :=
    if h : k < lit.size then
      if byteAt b (i + k) == lit[k] then go (k + 1) else none
    else some (i + lit.size)
  termination_by lit.size - k

/-- The position of the `"` that ends the string whose contents start at `j`, if none of its bytes is a `\` or a
control character: `Json.parse` reads an escape and refuses a control character, so this reader leaves both to it. -/
def strEnd (b : ByteArray) (j : Nat) : Option Nat :=
  if h : j < b.size then
    let c := b[j]
    if c == 34 then some j else if c == 92 || c < 32 then none else strEnd b (j + 1)
  else none
termination_by b.size - j

/-- A string at `i` (`"`, its UTF-8 bytes, `"`) and the position after it. -/
@[inline] def str? (b : ByteArray) (i : Nat) : Option (String × Nat) := do
  guard (byteAt b i == 34)
  let e ← strEnd b (i + 1)
  return (← String.fromUTF8? (b.extract (i + 1) e), e + 1)

@[inline] def isDigit (c : UInt8) : Bool := 48 ≤ c && c ≤ 57

/-- The decimal digits from `j` on, read into `acc`, and the position after them. -/
def digits (b : ByteArray) (j acc : Nat) : Nat × Nat :=
  if h : j < b.size then
    if isDigit b[j] then digits b (j + 1) (10 * acc + (b[j] - 48).toNat) else (acc, j)
  else (acc, j)
termination_by b.size - j

/-- A natural number at `i` as `toString` writes one (no sign, no leading zero) and the position after it. -/
@[inline] def nat? (b : ByteArray) (i : Nat) : Option (Nat × Nat) :=
  let c := byteAt b i
  if c == 48 then if isDigit (byteAt b (i + 1)) then none else some (0, i + 1)
  else if isDigit c then some (digits b i 0) else none

/-- 16 lowercase hex digits from `i` on, most significant first (`Digest.ofHex?`). -/
def hex16 (b : ByteArray) (i : Nat) : Option UInt64 := go 0 0
where
  go (k : Nat) (v : UInt64) : Option UInt64 :=
    if k < 16 then
      let c := byteAt b (i + k)
      if 48 ≤ c && c ≤ 57 then go (k + 1) (v <<< 4 ||| (c - 48).toUInt64)
      else if 97 ≤ c && c ≤ 102 then go (k + 1) (v <<< 4 ||| (c - 87).toUInt64)
      else none
    else some v
  termination_by 16 - k

/-- A digest at `i` (`"`, 32 lowercase hex digits, `"`: `toJson`, `Digest.ofHex?`) and the position after it. -/
@[inline] def digest? (b : ByteArray) (i : Nat) : Option (ModuleUsage.Digest × Nat) := do
  guard (byteAt b i == 34 && byteAt b (i + 33) == 34)
  return (⟨← hex16 b (i + 1), ← hex16 b (i + 17)⟩, i + 34)

/-- `true` or `false` at `i` and the position after it. -/
@[inline] def bool? (b : ByteArray) (i : Nat) : Option (Bool × Nat) :=
  match lit? b i "true".toUTF8 with
  | some j => some (true, j)
  | none => (false, ·) <$> lit? b i "false".toUTF8

/-- The components of a name from `j` on, each a string or a number, added to `n`, up to the `]` that ends them, and
the position after it. -/
partial def comps (b : ByteArray) (j : Nat) (n : Name) : Option (Name × Nat) := do
  let (n, k) ← if byteAt b j == 34 then (fun (s, k) => (Name.mkStr n s, k)) <$> str? b j
    else (fun (v, k) => (Name.mkNum n v, k)) <$> nat? b j
  match byteAt b k with
  | 44 => comps b (k + 1) n
  | 93 => some (n, k + 1)
  | _ => none

/-- A name at `i` as `nameJsonInto` writes it (`[`, its components root first, `]`) and the position after it. -/
def name? (b : ByteArray) (i : Nat) : Option (Name × Nat) :=
  if byteAt b i != 91 then none
  else if byteAt b (i + 1) == 93 then some (.anonymous, i + 2)
  else comps b (i + 1) .anonymous

/-- The elements of an array from `j` on, each read by `elem`, added to `acc`, up to the `]` that ends them, and the
position after it. -/
@[specialize] partial def elems (elem : ByteArray → Nat → Option (α × Nat)) (b : ByteArray) (j : Nat)
    (acc : Array α) : Option (Array α × Nat) := do
  let (a, k) ← elem b j
  match byteAt b k with
  | 44 => elems elem b (k + 1) (acc.push a)
  | 93 => some (acc.push a, k + 1)
  | _ => none

/-- An array at `i` whose elements `elem` reads, and the position after it. -/
@[inline] def arr? (elem : ByteArray → Nat → Option (α × Nat)) (b : ByteArray) (i : Nat) :
    Option (Array α × Nat) :=
  if byteAt b i != 91 then none
  else if byteAt b (i + 1) == 93 then some (#[], i + 2)
  else elems elem b (i + 1) #[]

/-- A pair at `i` (`[`, its first element, `,`, its second, `]`) and the position after it. -/
@[inline] def pair? (fa : ByteArray → Nat → Option (α × Nat)) (fb : ByteArray → Nat → Option (β × Nat))
    (b : ByteArray) (i : Nat) : Option ((α × β) × Nat) := do
  guard (byteAt b i == 91)
  let (x, j) ← fa b (i + 1)
  guard (byteAt b j == 44)
  let (y, k) ← fb b (j + 1)
  guard (byteAt b k == 93)
  return ((x, y), k + 1)

/-- A name with a digest, as `writeUsage` writes the elements of most of its lists. -/
def nameDigest? : ByteArray → Nat → Option ((Name × ModuleUsage.Digest) × Nat) := pair? name? digest?

/-- A map of the pairs at `i`, each inserted in its order (`FromJson UsageSidecar`), and the position after them. -/
@[inline] def nameMap? (b : ByteArray) (i : Nat) : Option (NameMap ModuleUsage.Digest × Nat) := do
  let (ps, j) ← arr? nameDigest? b i
  return (ps.foldl (init := {}) fun m (n, d) => m.insert n d, j)

def twoNameDigest? (b : ByteArray) (i : Nat) :
    Option ((Name × Name × ModuleUsage.Digest) × Nat) := do
  guard (byteAt b i == 91)
  let (a, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (c, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (d, i) ← digest? b (i + 1)
  guard (byteAt b i == 93)
  return ((a, c, d), i + 1)

def threeNameDigest? (b : ByteArray) (i : Nat) :
    Option ((Name × Name × Name × ModuleUsage.Digest) × Nat) := do
  guard (byteAt b i == 91)
  let (a, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (c, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (e, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (d, i) ← digest? b (i + 1)
  guard (byteAt b i == 93)
  return ((a, c, e, d), i + 1)

def nullableDigest? (b : ByteArray) (i : Nat) : Option (Option ModuleUsage.Digest × Nat) :=
  match lit? b i "null".toUTF8 with
  | some i => some (none, i)
  | none => (fun (d, i) => (some d, i)) <$> digest? b i

/-- A row of `closureFlat` (`FlatRow`) at `i` and the position after it. -/
def flatRow? (b : ByteArray) (i : Nat) : Option (FlatRow × Nat) := do
  guard (byteAt b i == 91)
  let (module, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (isExported, i) ← bool? b (i + 1)
  guard (byteAt b i == 44)
  let (importAll, i) ← bool? b (i + 1)
  guard (byteAt b i == 44)
  let (hasData, i) ← bool? b (i + 1)
  guard (byteAt b i == 44)
  let (irPhases, i) ← nat? b (i + 1)
  guard (byteAt b i == 44)
  let (hasIR, i) ← bool? b (i + 1)
  guard (byteAt b i == 44)
  let (imports?, i) ← nullableDigest? b (i + 1)
  guard (byteAt b i == 44)
  let (table?, i) ← nullableDigest? b (i + 1)
  guard (byteAt b i == 93)
  return ({ module := module, isExported, importAll, hasData, irPhases, hasIR, imports?, table? }, i + 1)

/-- A compiler-table record at `i` (`{"digest":D,"digests":[[name, D or null], ...]}`): its digest, and the position
after it. -/
def table? (b : ByteArray) (i : Nat) : Option (ModuleUsage.Digest × Nat) := do
  let i ← lit? b i "{\"digest\":".toUTF8
  let (digest, i) ← digest? b i
  let i ← lit? b i ",\"digests\":".toUTF8
  let (_, i) ← arr? (pair? name? nullableDigest?) b i
  guard (byteAt b i == 125)
  return (digest, i + 1)

/-- An `importedClosureParts` row: module, order digest, table-part digests. -/
def closurePartsRow? (b : ByteArray) (i : Nat) :
    Option ((Name × ModuleUsage.Digest × Array ModuleUsage.Digest) × Nat) := do
  guard (byteAt b i == 91)
  let (m, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (o, i) ← digest? b (i + 1)
  guard (byteAt b i == 44)
  let (t, i) ← arr? digest? b (i + 1)
  guard (byteAt b i == 93)
  return ((m, o, t), i + 1)

/-- An `extraUses` row: module, kind, declaration. -/
def extraUse? (b : ByteArray) (i : Nat) : Option ((Name × String × Name) × Nat) := do
  guard (byteAt b i == 91)
  let (m, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (k, i) ← str? b (i + 1)
  guard (byteAt b i == 44)
  let (d, i) ← name? b (i + 1)
  guard (byteAt b i == 93)
  return ((m, k, d), i + 1)

/-- A `wholeConstructs` row: read, module or null, construct. -/
def wholeConstruct? (b : ByteArray) (i : Nat) : Option ((String × Option Name × Name) × Nat) := do
  guard (byteAt b i == 91)
  let (w, i) ← str? b (i + 1)
  guard (byteAt b i == 44)
  let (m?, i) ← match lit? b (i + 1) "null".toUTF8 with
    | some i => pure (none, i)
    | none => (fun (m, i) => (some m, i)) <$> name? b (i + 1)
  guard (byteAt b i == 44)
  let (k, i) ← name? b (i + 1)
  guard (byteAt b i == 93)
  return ((w, m?, k), i + 1)

/-- A `treeWhole` row (`ModuleUsage.treeWholeJsonInto`): extension, cause. -/
def treeWhole? (b : ByteArray) (i : Nat) : Option ((Name × ModuleUsage.WholeCause) × Nat) := do
  guard (byteAt b i == 91)
  let (ext, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (cause, i) ← str? b (i + 1)
  guard (byteAt b i == 93)
  return ((ext, ← ModuleUsage.WholeCause.ofName? cause), i + 1)
/-- A string of hex words at `i` (`ModuleUsage.hexWordsJsonInto`) and the position after it. -/
def hexWords? (b : ByteArray) (i : Nat) : Option (Array UInt64 × Nat) := do
  guard (byteAt b i == 34)
  let e ← strEnd b (i + 1)
  let n := e - (i + 1)
  guard (n % 16 == 0)
  let ws ← (Array.range (n / 16)).mapM fun k => hex16 b (i + 1 + 16 * k)
  return (ws, e + 1)

/-- An index entry at `i` (`ModuleUsage.treeEntryJsonInto`) and the position after it. -/
def treeEntry? (b : ByteArray) (i : Nat) : Option (ModuleUsage.TreeEntry × Nat) := do
  guard (byteAt b i == 91)
  let (bucket, i) ← hexWords? b (i + 1)
  let #[bucket, tree] := bucket | none
  guard (byteAt b i == 44)
  let (path, i) ← hexWords? b (i + 1)
  guard (byteAt b i == 44)
  let (names, i) ← hexWords? b (i + 1)
  guard (byteAt b i == 44)
  let (digest, i) ← digest? b (i + 1)
  guard (byteAt b i == 93)
  return ({ bucket, tree, path, names, digest }, i + 1)

def treeKind? (b : ByteArray) (i : Nat) : Option (ModuleUsage.TreeKind × Nat) := do
  let (k, i) ← nat? b i
  return (← ModuleUsage.TreeKind.ofNat? k, i)

/-- A module's entries of one indexed extension (`ModuleUsage.treeExportJsonInto`). -/
def treeExport? (b : ByteArray) (i : Nat) : Option (ModuleUsage.TreeExport × Nat) := do
  guard (byteAt b i == 91)
  let (ext, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (kind, i) ← treeKind? b (i + 1)
  guard (byteAt b i == 44)
  let (entries, i) ← arr? treeEntry? b (i + 1)
  guard (byteAt b i == 93)
  return ({ ext, kind, entries }, i + 1)

/-- A `module` file's `exported` object at `i` (`ImporterView`) and the position after it. -/
def exportedView? (b : ByteArray) (i : Nat) : Option (ImporterView × Nat) := do
  let i ← lit? b i "{\"closure\":".toUTF8
  let (closure, i) ← digest? b i
  let i ← lit? b i ",\"extDecls\":".toUTF8
  let (extDecls, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"extInsts\":".toUTF8
  let (extInsts, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"extMods\":".toUTF8
  let (extMods, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"extScopes\":".toUTF8
  let (extScopes, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"extTrees\":".toUTF8
  let (extTrees, i) ← arr? treeExport? b i
  let i ← lit? b i ",\"headerDigest\":".toUTF8
  let (headerDigest, i) ← digest? b i
  let i ← lit? b i ",\"importedClosures\":[]".toUTF8
  let i ← lit? b i ",\"imports\":".toUTF8
  let (imports, i) ← digest? b i
  let i ← lit? b i ",\"indirect\":".toUTF8
  let (indirect, i) ← arr? name? b i
  let i ← lit? b i ",\"moduleDigest\":".toUTF8
  let (moduleDigest, i) ← digest? b i
  let i ← lit? b i ",\"own\":".toUTF8
  let (own, i) ← nameMap? b i
  let i ← lit? b i ",\"ownTheorems\":".toUTF8
  let (ownTheorems, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"provides\":".toUTF8
  let (provides, i) ← pair? (arr? name?) (arr? name?) b i
  let i ← lit? b i ",\"providesDigest\":".toUTF8
  let (providesDigest, i) ← digest? b i
  let i ← lit? b i ",\"specKeys\":".toUTF8
  let (specKeys, i) ← arr? (pair? digest? name?) b i
  let i ← lit? b i ",\"table\":".toUTF8
  let (table, i) ← table? b i
  guard (byteAt b i == 125)
  let view : ImporterView := {
    extDecls, extInsts, extMods, extScopes, extTrees, ownTheorems, headerDigest, closure, imports, indirect,
    moduleDigest, own, provides, providesDigest, specKeys, table }
  return (view, i + 1)

/-- A `readTrees` row (`ModuleUsage.treeReadJsonInto`): extension, kind, trie, whole digest, selection digest, fixed
nodes. -/
def readTree? (b : ByteArray) (i : Nat) : Option (ModuleUsage.TreeRead × Nat) := do
  guard (byteAt b i == 91)
  let (ext, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (kind, i) ← treeKind? b (i + 1)
  guard (byteAt b i == 44)
  let (trie, i) ← nat? b (i + 1)
  guard (byteAt b i == 44)
  let (whole, i) ← digest? b (i + 1)
  guard (byteAt b i == 44)
  let (selection, i) ← digest? b (i + 1)
  guard (byteAt b i == 44)
  let (fixed, i) ← hexWords? b (i + 1)
  guard (byteAt b i == 93)
  return ({ ext, kind, trie := trie.toUInt64, whole, selection, fixed }, i + 1)

/-- An `uncovered` row (`ModuleUsage.treeUncoveredJsonInto`): rule, module, extension, trie. -/
def treeUncovered? (b : ByteArray) (i : Nat) : Option (ModuleUsage.TreeUncovered × Nat) := do
  guard (byteAt b i == 91)
  let (rule, i) ← str? b (i + 1)
  guard (byteAt b i == 44)
  let (module, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (ext, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (trie, i) ← nat? b (i + 1)
  guard (byteAt b i == 93)
  return ({ rule, module, ext, trie := trie.toUInt64 }, i + 1)

/-- The queries at `i` (`ModuleUsage.treeQueriesJsonInto`) and the position after them. -/
def treeQueries? (b : ByteArray) (i : Nat) : Option (ModuleUsage.TreeQueries × Nat) := do
  let i ← lit? b i "{\"keys\":".toUTF8
  let (keys, i) ← hexWords? b i
  let code (b : ByteArray) (i : Nat) : Option (UInt64 × Nat) := do
    let (k, j) ← nat? b i
    return (← keys[k]?, j)
  let i ← lit? b i ",\"names\":".toUTF8
  let (names, i) ← hexWords? b i
  let i ← lit? b i ",\"symbols\":".toUTF8
  let (symbols, i) ← hexWords? b i
  let i ← lit? b i ",\"trees\":".toUTF8
  let trie (b : ByteArray) (i : Nat) : Option (ModuleUsage.TreeQuerySet × Nat) := do
    guard (byteAt b i == 91)
    let (ext, i) ← name? b (i + 1)
    guard (byteAt b i == 44)
    let (trie, i) ← nat? b (i + 1)
    guard (byteAt b i == 44)
    let (strict, i) ← arr? (arr? code) b (i + 1)
    guard (byteAt b i == 44)
    let (unify, i) ← arr? (arr? code) b (i + 1)
    guard (byteAt b i == 44)
    let (buckets, i) ← arr? code b (i + 1)
    guard (byteAt b i == 93)
    return ({ ext, trie := trie.toUInt64, strict, unify, buckets }, i + 1)
  let (trees, i) ← arr? trie b i
  guard (byteAt b i == 125)
  return ({ trees, names, symbols }, i + 1)
-- the `do` block reads every field of the layout in turn: one nested `let` per field, past the default depth
set_option maxRecDepth 2048 in
/--
The sidecar of `b` if `b` is in the layout `writeUsage` writes (the module docstring above), `some none` if it is but
has another format version than `ModuleUsage.usageVersion`, and `none` if it is not. Where it returns `some`, `b` is
valid UTF-8 and JSON, and `parseUsageSidecar.parse` returns the same value: it reads the same fields, each under the
rule of its `FromJson` instance, and each string as `Json.parse` does one without an escape.
-/
def decode? (b : ByteArray) : Option (Option UsageSidecar) := do
  let i ← lit? b 0 "{\"closure\":".toUTF8
  let (closure, i) ← digest? b i
  let i ← lit? b i ",\"closureFlat\":".toUTF8
  let (closureFlat, i) ← arr? flatRow? b i
  let i ← lit? b i ",\"closureParts\":".toUTF8
  let (closureParts, i) ← pair? digest? (arr? digest?) b i
  let i ← lit? b i ",\"digested\":".toUTF8
  let (digested, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"digestedE\":".toUTF8
  let (digestedE, i) ← arr? nameDigest? b i
  let (exported?, i) ← match lit? b i ",\"exported\":".toUTF8 with
    | some i => (fun (v, i) => (some v, i)) <$> exportedView? b i
    | none => some (none, i)
  let i ← lit? b i ",\"extDecls\":".toUTF8
  let (extDecls, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"extInsts\":".toUTF8
  let (extInsts, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"extMods\":".toUTF8
  let (extMods, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"extScopes\":".toUTF8
  let (extScopes, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"extTrees\":".toUTF8
  let (extTrees, i) ← arr? treeExport? b i
  let i ← lit? b i ",\"extra\":".toUTF8
  let (extra, i) ← arr? (pair? name? bool?) b i
  let i ← lit? b i ",\"extraUses\":".toUTF8
  let (extraUses, i) ← arr? extraUse? b i
  let i ← lit? b i ",\"found\":".toUTF8
  let (found, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"foundAll\":".toUTF8
  let (foundAll, i) ← nullableDigest? b i
  let i ← lit? b i ",\"foundE\":".toUTF8
  let (foundE, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"headerDigest\":".toUTF8
  let (headerDigest, i) ← digest? b i
  let i ← lit? b i ",\"importedClosureParts\":".toUTF8
  let (partRows, i) ← arr? closurePartsRow? b i
  let importedClosureParts : NameMap (ModuleUsage.Digest × Array ModuleUsage.Digest) :=
    partRows.foldl (init := {}) fun m (n, o, t) => m.insert n (o, t)
  let i ← lit? b i ",\"importedClosures\":".toUTF8
  let (importedClosures, i) ← nameMap? b i
  let i ← lit? b i ",\"importedDigests\":".toUTF8
  let (importedDigests, i) ← nameMap? b i
  let i ← lit? b i ",\"imports\":".toUTF8
  let (imports, i) ← digest? b i
  let i ← lit? b i ",\"indirect\":".toUTF8
  let (indirect, i) ← arr? name? b i
  let i ← lit? b i ",\"librarySimprocs\":".toUTF8
  let (librarySimprocs, i) ← arr? (pair? name? name?) b i
  let i ← lit? b i ",\"moduleDigest\":".toUTF8
  let (moduleDigest, i) ← digest? b i
  let i ← lit? b i ",\"noskip\":".toUTF8
  let (noskip, i) ← bool? b i
  let i ← lit? b i ",\"own\":".toUTF8
  let (ownRows, i) ← arr? nameDigest? b i
  let own : NameMap ModuleUsage.Digest := ownRows.foldl (init := {}) fun m (n, d) => m.insert n d
  let i ← lit? b i ",\"ownParts\":".toUTF8
  let (ownPartRows, i) ← arr? digest? b i
  let ownParts := partsMap (ownRows.map (·.1)) ownPartRows
  let i ← lit? b i ",\"ownTheorems\":".toUTF8
  let (ownTheorems, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"provides\":".toUTF8
  let (provides, i) ← pair? (arr? name?) (arr? name?) b i
  let i ← lit? b i ",\"providesDigest\":".toUTF8
  let (providesDigest, i) ← digest? b i
  let i ← lit? b i ",\"readDecls\":".toUTF8
  let (readDecls, i) ← arr? threeNameDigest? b i
  let i ← lit? b i ",\"readDeclsE\":".toUTF8
  let (readDeclsE, i) ← arr? threeNameDigest? b i
  let i ← lit? b i ",\"readHeaders\":".toUTF8
  let (readHeaders, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"readHeadersE\":".toUTF8
  let (readHeadersE, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"readInstances\":".toUTF8
  let (readInstances, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"readModules\":".toUTF8
  let (readModules, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"readModulesE\":".toUTF8
  let (readModulesE, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"readScopes\":".toUTF8
  let (readScopes, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"readStates\":".toUTF8
  let (readStates, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"readTrees\":".toUTF8
  let (readTrees, i) ← arr? readTree? b i
  let i ← lit? b i ",\"recorderHeapFailure\":".toUTF8
  let (recorderHeapFailure, i) ← match lit? b i "null".toUTF8 with
    | some i => some (none, i)
    | none => (fun (s, i) => (some s, i)) <$> str? b i
  let i ← lit? b i ",\"resolvedAll\":".toUTF8
  let (resolvedAll, i) ← bool? b i
  let i ← lit? b i ",\"resolvedDigest\":".toUTF8
  let (resolvedDigest, i) ← digest? b i
  let i ← lit? b i ",\"sealedReads\":".toUTF8
  let (sealedReads, i) ← arr? name? b i
  let i ← lit? b i ",\"sealedReadsComplete\":".toUTF8
  let (sealedReadsComplete, i) ← bool? b i
  let i ← lit? b i ",\"specKeys\":".toUTF8
  let (specKeys, i) ← arr? (pair? digest? name?) b i
  let i ← lit? b i ",\"specLookups\":".toUTF8
  let (specLookups, i) ← arr? (pair? digest? digest?) b i
  let i ← lit? b i ",\"table\":".toUTF8
  let (table, i) ← table? b i
  let i ← lit? b i ",\"treeQueries\":".toUTF8
  let (treeQueries, i) ← treeQueries? b i
  let i ← lit? b i ",\"treeWhole\":".toUTF8
  let (treeWhole, i) ← arr? treeWhole? b i
  let i ← lit? b i ",\"uncovered\":".toUTF8
  let (uncovered, i) ← arr? treeUncovered? b i
  let i ← lit? b i ",\"used\":".toUTF8
  let (used, i) ← arr? (pair? name? (arr? nameDigest?)) b i
  let i ← lit? b i ",\"usedBodyReads\":".toUTF8
  let (usedBodyReads, i) ← arr? (pair? name? (arr? name?)) b i
  let i ← lit? b i ",\"usedBodyRecorders\":".toUTF8
  let (usedBodyRecorders, i) ← arr? str? b i
  let i ← lit? b i ",\"usedE\":".toUTF8
  let (usedE, i) ← arr? (pair? name? (arr? nameDigest?)) b i
  let i ← lit? b i ",\"usedParts\":".toUTF8
  let (usedParts, i) ← arr? (arr? digest?) b i
  let i ← lit? b i ",\"version\":".toUTF8
  let (version, i) ← nat? b i
  let i ← lit? b i ",\"wholeConstructs\":".toUTF8
  let (wholeConstructs, i) ← arr? wholeConstruct? b i
  guard (byteAt b i == 125 && i + 1 == b.size)
  -- only a text in the layout reads as another version's: a text cut short or broken past `version` is not one
  if version != ModuleUsage.usageVersion then return none
  return some {
    extDecls, extInsts, extMods, extScopes, extTrees, ownTheorems, headerDigest, found, foundAll
    readDecls, readHeaders, readInstances, readModules, readScopes, readStates, readTrees, treeQueries, uncovered
    treeWhole, librarySimprocs
    noskip, recorderHeapFailure, moduleDigest, closure, closureParts, importedClosureParts, digested, importedClosures
    importedDigests, own, ownParts, used, usedParts, usedBodyReads, usedBodyRecorders
    extra := extra.map (·.1), extraUses, wholeConstructs
    resolvedDigest, resolvedAll, sealedReads, sealedReadsComplete, providesDigest, provides, indirect, specKeys, specLookups
    imports, table, closureFlat
    exported? := exported?.map fun v => {v with sealedReads, sealedReadsComplete, recorderHeapFailure}
    usedE, foundE, readDeclsE, readModulesE, readHeadersE, digestedE
  }

/-- The position just past the first `pat` in `b` at or after `i`, or none. -/
partial def findAfter (b pat : ByteArray) (i : Nat := 0) : Option Nat :=
  if i + pat.size > b.size then none
  else if matchFrom i 0 then some (i + pat.size)
  else findAfter b pat (i + 1)
where
  matchFrom (i k : Nat) : Bool := k ≥ pat.size || (byteAt b (i + k) == byteAt pat k && matchFrom i (k + 1))

/-- The self-check misses (`uncovered`) of the `.usage` bytes `b`, read without the rest of the record, or none if the
bytes hold no such field. -/
public def uncovered? (b : ByteArray) : Option (Array ModuleUsage.TreeUncovered) := do
  let i ← findAfter b ",\"uncovered\":".toUTF8
  return (← arr? treeUncovered? b i).1

end UsageLayout

/-- The parts of a module's `.usage` that its importers' checks read (`importUsage?`), which its `.usekey` carries
(`UsekeySidecar.importer`): a `UsageSidecar` without the lists only the module's own checks read. -/
public structure UsageImport extends ModuleUsage.OwnReadDigests where
  moduleDigest : ModuleUsage.Digest
  closure : ModuleUsage.Digest
  /-- Each direct import's `closure` as the module's compile computed it (`UsageSidecar.importedClosures`):
  `UsageDecide.edgesCurrent` compares them with the imports' current ones. -/
  importedClosures : Array (Name × ModuleUsage.Digest)
  own : NameMap ModuleUsage.Digest
  /-- The parts of each own constant (`UsageSidecar.ownParts`), empty if its record gives none (LINUX-4034). -/
  ownParts : NameMap ModuleUsage.Digest := {}
  providesDigest : ModuleUsage.Digest
  provides : Array Name × Array Name
  indirect : Array Name
  /-- `Lean.ModuleUsage.providedIds provides`, computed when a dependent's `UsageDecide.resolvedChanges?` first
  asks about the module, at most once per parse: every importer shares the parse the build's sidecar cache keeps. -/
  providedIds : Thunk (Array (ModuleUsage.Digest × UInt8))
  /-- `Lean.ModuleUsage.resolvedId` of each name of `indirect`, computed once per parse as `providedIds` is. -/
  indirectIds : Thunk (Array ModuleUsage.Digest)
  /-- The low 32 bits of the `Name.hash` of each kernel constant of `provides`, in its order, computed once per parse as
  `providedIds` is: scalars, so that `UsageDecide.kernelDuplicate?` scans them without following a pointer each. -/
  kernelLows : Thunk (Array UInt32)
  specKeys : Array (ModuleUsage.Digest × Name)
  /-- The readers past the seal that the module's compile named (`UsageSidecar.sealedReads`): an importer of a module
  with any compiles (`UsageDecide.decide`). -/
  sealedReads : Array Name
  /-- Whether `sealedReads` lists every read (`UsageSidecar.sealedReadsComplete`). -/
  sealedReadsComplete : Bool
  /-- Why the module's recorder heap was not reserved (`UsageSidecar.recorderHeapFailure`). -/
  recorderHeapFailure : Option String := none
  /-- The digest of the module's header imports (`ImporterView.imports`). -/
  imports : ModuleUsage.Digest
  /-- The digest of the module's compiler-table record at this level (`ImporterView.table`). -/
  table : ModuleUsage.Digest
  /-- The module's closure parts (`UsageSidecar.closureParts`), if its record gives them (LINUX-4034). -/
  closureParts? : Option (ModuleUsage.Digest × Array ModuleUsage.Digest) := none
  deriving TypeName

/-- Reads the fields an importer checks from an importer view of a module's views record (`.usekeyviews`,
`BoundView.full?`). Its names share their prefixes (`intern`): the build keeps the parse (`BuildContext.usageViews`),
and the names of a module have long prefixes in common. -/
public def UsageImport.ofJson? (j : Json) : Except String UsageImport := do
    let own ← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "own"
    let specKeys ← j.getObjValAs? (Array (ModuleUsage.Digest × SidecarName)) "specKeys"
    let (kernel, exported) ← providesOfJson (← j.getObjVal? "provides")
    let extensions ← readDigestsOfJson j
    let indirect ← namesOfJson (← j.getObjVal? "indirect")
    let moduleDigest ← j.getObjValAs? ModuleUsage.Digest "moduleDigest"
    let closure ← j.getObjValAs? ModuleUsage.Digest "closure"
    let importedClosures ← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "importedClosures"
    let providesDigest ← j.getObjValAs? ModuleUsage.Digest "providesDigest"
    let sealedReads ← namesOfJson (← j.getObjVal? "sealedReads")
    let sealedReadsComplete ← j.getObjValAs? Bool "sealedReadsComplete"
    -- absent from a key written before the field: no failure, as that toolchain could not have one
    let recorderHeapFailure ← fromJson? (α := Option String) (j.getObjValD "recorderHeapFailure")
    let imports ← j.getObjValAs? ModuleUsage.Digest "imports"
    let table ← j.getObjValAs? ModuleUsage.Digest "table"
    let interned : NameIntern _ := do
      let extensions ← internReadDigests extensions
      let kernel ← kernel.mapM intern
      let exported ← exported.mapM intern
      let own ← own.foldlM (init := ({} : NameMap ModuleUsage.Digest)) fun m (n, d) =>
        return m.insert (← intern n.name) d
      let indirect ← indirect.mapM intern
      let specKeys ← specKeys.mapM fun (d, n) => return (d, ← intern n.name)
      let importedClosures ← importedClosures.mapM fun (n, d) => return (← intern n.name, d)
      return ((kernel, exported), own, indirect, specKeys, importedClosures, extensions)
    let (provides, own, indirect, specKeys, importedClosures, extensions) := interned.run' {}
    return {
      toOwnReadDigests := extensions
      moduleDigest, closure, importedClosures, own, providesDigest, provides, indirect, specKeys, sealedReads
      sealedReadsComplete, recorderHeapFailure, imports, table
      closureParts? := (j.getObjValAs? (ModuleUsage.Digest × Array ModuleUsage.Digest) "closureParts").toOption
      ownParts := ((j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "ownParts").toOption.getD #[]).foldl
        (init := {}) fun m (n, d) => m.insert n.name d
      providedIds := .mk fun _ => ModuleUsage.providedIds provides
      indirectIds := .mk fun _ => indirect.map ModuleUsage.resolvedId
      kernelLows := .mk fun _ => provides.1.map (·.hash.toUInt32)
    }

public instance : FromJson UsageImport := ⟨UsageImport.ofJson?⟩

/--
The head of an importer view (`.usekey` version 28, `doc/dev/usekey.md`): the fields of the view that the key's own
checks and every importer's key read, so that the key holds them and not the view (`UsageImport`), which a decision
reads from the module's views record (`BoundView.full?`). `importedClosures` only in the private view's head.
-/
public structure ImportHead where
  closure : ModuleUsage.Digest
  importedClosures : Array (Name × ModuleUsage.Digest) := #[]
  imports : ModuleUsage.Digest
  moduleDigest : ModuleUsage.Digest
  table : ModuleUsage.Digest
  deriving BEq, Inhabited

instance : FromJson ImportHead where
  fromJson? j := do
    let importedClosures ← match j.getObjVal? "importedClosures" with
      | .ok ic => (·.map fun (n, d) => (n.name, d)) <$> fromJson? (α := Array (SidecarName × ModuleUsage.Digest)) ic
      | .error _ => pure #[]
    return {
      closure := ← j.getObjValAs? ModuleUsage.Digest "closure", importedClosures
      imports := ← j.getObjValAs? ModuleUsage.Digest "imports"
      moduleDigest := ← j.getObjValAs? ModuleUsage.Digest "moduleDigest"
      table := ← j.getObjValAs? ModuleUsage.Digest "table" }

/-- The keys of a head (`ImportHead`). -/
def importHeadKeys : Array String := #["closure", "importedClosures", "imports", "moduleDigest", "table"]

/-- The head as the key holds it, `importedClosures` with it when `withClosures` (the private view's). -/
def ImportHead.json (h : ImportHead) (withClosures : Bool) : Json :=
  Json.mkObj <| [("closure", toJson h.closure)] ++
    (if withClosures then [("importedClosures", Json.arr <| h.importedClosures.map fun (n, d) =>
      Json.arr #[ModuleUsage.nameToJson n, toJson d])] else []) ++
    [("imports", toJson h.imports), ("moduleDigest", toJson h.moduleDigest), ("table", toJson h.table)]

/-- Whether the view `v` has the head `h`'s fields, `importedClosures` too when `withClosures`. -/
def ImportHead.describes (h : ImportHead) (v : UsageImport) (withClosures : Bool) : Bool :=
  h.closure == v.closure && h.imports == v.imports && h.moduleDigest == v.moduleDigest && h.table == v.table &&
    (!withClosures || h.importedClosures == v.importedClosures)

/-- A key's name of its views record (`.usekeyviews`, the pack's record `w`): its digest, and the sizes of the private
view and of a `module` file's exported view, which follows it. -/
public structure ViewsRef where
  digest : ModuleUsage.Digest
  importer : Nat
  importerE? : Option Nat
  deriving BEq, Inhabited

instance : FromJson ViewsRef where
  fromJson? j := return {
    digest := ← j.getObjValAs? ModuleUsage.Digest "digest", importer := ← j.getObjValAs? Nat "importer"
    importerE? := ← j.getObjValAs? (Option Nat) "importerE" }

def ViewsRef.json (v : ViewsRef) : Json :=
  Json.mkObj [("digest", toJson v.digest), ("importer", toJson v.importer), ("importerE", toJson v.importerE?)]

/--
An importee's view at one level as its key binds it (`keyView`): the view's head, whether it is a `module` file's
exported view, and where the whole view is, the views record the key names (`views`) beside `records`, the `.olean`
beside which the importee's records lie (`importRecordsOlean`). The checks that read only the head read it here
(`BoundView.closure`, ...); a decision that reads more reads the view (`BoundView.full?`).
-/
public structure BoundView where
  head : ImportHead
  exported : Bool
  views : ViewsRef
  records : FilePath
  deriving Inhabited

@[inline] public def BoundView.closure (b : BoundView) : ModuleUsage.Digest := b.head.closure
@[inline] public def BoundView.imports (b : BoundView) : ModuleUsage.Digest := b.head.imports
@[inline] public def BoundView.moduleDigest (b : BoundView) : ModuleUsage.Digest := b.head.moduleDigest
@[inline] public def BoundView.table (b : BoundView) : ModuleUsage.Digest := b.head.table
@[inline] public def BoundView.importedClosures (b : BoundView) : Array (Name × ModuleUsage.Digest) :=
  b.head.importedClosures

/-- The `.usage`'s own fields that its importers read at the private level. -/
public def UsageSidecar.privateView (u : UsageSidecar) : ImporterView where
  toOwnReadDigests := u.toOwnReadDigests
  moduleDigest := u.moduleDigest
  closure := u.closure
  imports := u.imports
  own := u.own
  providesDigest := u.providesDigest
  provides := u.provides
  indirect := u.indirect
  specKeys := u.specKeys
  table := u.table
  sealedReads := u.sealedReads
  sealedReadsComplete := u.sealedReadsComplete
  recorderHeapFailure := u.recorderHeapFailure
  closureParts? := some u.closureParts
  ownParts := u.ownParts

/-- A view of the module's `.usekey` (`UsekeySidecar.importer`, `importerE?`): `v`'s fields that `UsageImport` reads,
with `importedClosures`, the module's direct imports' closures as its compile computed them (empty for the exported
view). `recorderHeapFailure` is written only when the compile's recorder heap was not reserved, so that every other key
has the bytes it had before the field; a reader takes its absence for none (`UsageImport.ofJson?`). -/
public def ImporterView.importerJson (v : ImporterView) (importedClosures : NameMap ModuleUsage.Digest) : Json :=
  let names (ns : Array Name) := Json.arr (ns.map ModuleUsage.nameToJson)
  Json.mkObj <| [
    ("closure", toJson v.closure),
    ("extDecls", twoNameDigestJson v.extDecls),
    ("extInsts", nameDigestJson v.extInsts),
    ("extMods", nameDigestJson v.extMods),
    ("extScopes", twoNameDigestJson v.extScopes),
    ("extTrees", Json.arr <| v.extTrees.map fun x =>
      Json.arr #[ModuleUsage.nameToJson x.ext, toJson x.kind.toNat, Json.arr (x.entries.map (·.toJson))]),
    ("headerDigest", toJson v.headerDigest),
    ("importedClosures", Json.arr <| importedClosures.foldl (init := #[]) fun (a : Array Json) n d =>
      a.push (Json.arr #[ModuleUsage.nameToJson n, toJson d])),
    ("imports", toJson v.imports),
    ("indirect", names v.indirect),
    ("moduleDigest", toJson v.moduleDigest),
    ("own", Json.arr <| v.own.foldl (init := #[]) fun (a : Array Json) n d =>
      a.push (Json.arr #[ModuleUsage.nameToJson n, toJson d])),
    ("ownParts", Json.arr <| v.ownParts.foldl (init := #[]) fun (a : Array Json) n d =>
      a.push (Json.arr #[ModuleUsage.nameToJson n, toJson d])),
    ("ownTheorems", nameDigestJson v.ownTheorems),
    ("provides", Json.arr #[names v.provides.1, names v.provides.2]),
    ("providesDigest", toJson v.providesDigest)] ++
    (v.recorderHeapFailure.map fun why => ("recorderHeapFailure", toJson why)).toList ++ [
    ("sealedReads", names v.sealedReads),
    ("sealedReadsComplete", toJson v.sealedReadsComplete),
    ("specKeys", Json.arr (v.specKeys.map fun (d, n) => Json.arr #[toJson d, ModuleUsage.nameToJson n])),
    ("table", toJson v.table)] ++ (v.closureParts?.map fun p => ("closureParts", toJson p)).toList

/-- The keys of an importer view (`ImporterView.importerJson`: a views record's private view, and a `module` file's
exported view), each of which `UsageImport.ofJson?` reads. -/
def importerKeys : Array String := #["closure", "closureParts", "extDecls", "extInsts", "extMods", "extScopes",
  "extTrees", "headerDigest", "importedClosures", "imports", "indirect", "moduleDigest", "own", "ownParts",
  "ownTheorems", "provides", "providesDigest", "recorderHeapFailure", "sealedReads", "sealedReadsComplete", "specKeys",
  "table"]

/-- The format version of Lake's `.usekey` sidecar; Lake reads a key of any other version as absent. 27 joins the
module-file branch's 26 (round 2's 24, whose importer view (`ImporterView.importerJson`) carries `sealedReads` and
`sealedReadsComplete` over `.usage` 21, with a `module` file's fields: the pins and their hash, the closure strategy
`flat`, the importer's exported view; it reads `.usage` 24) and layer 1's `log` (`UsekeySidecar.log`), which the
release integration's 25 added to 24. Its importer views have one optional field, `recorderHeapFailure`, written only
for a compile whose recorder heap was not reserved and read as absent otherwise; it took no new number, as 27 had not
shipped when it was added. 28 keeps only each view's head (`ImportHead`) and names the views record (`ViewsRef`,
`doc/dev/usekey.md`). 31 (LINUX-4034) is over `.usage` version 31 and adds `closureParts` and `ownParts` to the
importer view. 32 (LINUX-4034) adds `directClosureParts` (`UsekeySidecar.directClosureParts?`). 33 (Key 2) is over
`.usage` version 33 and adds `extTrees` to the importer view. It is above every number the fork's branches and the
release integration write. -/
def usekeyVersion : Nat := 33

/--
The digest of the messages of a compile's log (`Lake.Log`, in JSON): its entries at level `info` and above, the ones a
Lake cache entry keeps of it (`Cache.writeOutputs`), so that a trace and a cache entry of one compile give one digest.
A `.usekey` records the one of the compile that wrote it (`UsekeySidecar.log`), so that a check never pairs one
compile's usage records with another compile's messages, which a keep replays (`Module.usageVerdict`).
-/
public def logDigest (log : Log) : ModuleUsage.Digest :=
  ModuleUsage.Digest.ofBytes (toJson (log.filter (·.level ≥ .info))).compress.toUTF8

/-- A module's `.usekey` sidecar: what Lake saw of the module's build when Lean wrote its `.usage`, and the parts of
that `.usage` its importers read. -/
structure UsekeySidecar where
  localHash : Hash
  /-- The digest of the bytes of the module's `.usage` (`ModuleUsage.Digest.ofBytes`) the key was written from: the
  module's own check takes the key first and accepts only that `.usage`. -/
  usage : ModuleUsage.Digest
  /-- The `contentHash` of the module's own `.olean` when the key was written. -/
  olean : ModuleUsage.Digest
  /-- `pinsHash` of `pins` over the module's import closure. -/
  modsys : ModuleUsage.Digest
  /-- The modules of the closure whose bytes the key pins (`UsageSidecar.pins`): every part, or only the IR. -/
  pins : Array (Name × Bool)
  /-- Whether the closure is checked row by row (`flatClosure` when the key was written): its check is then
  `UsageSidecar.flatClosureMismatch?`, not `closureHash` with `UsageDecide.edgesCurrent`. -/
  flat : Bool
  /-- `closureHash` of the module's direct imports. -/
  closure : ModuleUsage.Digest
  /-- The closure parts of the direct imports that are workspace modules (`UsageDecide.Facts.directModules`), as the
  compile imported them (`UsageSidecar.importedClosureParts`), folded part by part (`UsageDecide.foldClosureParts`), or
  `none` if one has none: a decision tells from the key which part of a changed closure changed
  (`UsageDecide.closureCause`), without reading the `.usage` (LINUX-4034). -/
  directClosureParts? : Option (ModuleUsage.Digest × Array ModuleUsage.Digest) := none
  /-- For each workspace `extra` module of the `.usage`: the `contentHash` of its `.olean` and its
  `moduleDigest`. -/
  extra : NameMap (ModuleUsage.Digest × ModuleUsage.Digest)
  /-- The head of the view of the `.usage` the key was written from that importers loading the module's private level
  read (`ImportHead`, with the imported closures): `olean` (and, for a `module` file, `parts?`) binds it to the module's
  outputs as `usage` binds the `.usage`. The view itself is in the views record (`views`). -/
  importer : ImportHead
  /-- The head of a `module` file's view for importers that load its exported level only, bound by `olean` alone. -/
  importerE? : Option ImportHead := none
  /-- The module's views record (`.usekeyviews`): the two views whose heads the key holds (`BoundView.full?`). -/
  views : ViewsRef
  /-- A `module` file's `.olean.server` and `.olean.private` hashes when the key was written. -/
  parts? : Option (ModuleUsage.Digest × ModuleUsage.Digest) := none
  /-- The input hash of the compile that wrote the key (`input`), if it records one (`Module.acceptUsekey`). -/
  input? : Option Hash := none
  /-- `logDigest` of the log of the compile that wrote the key (`log`): the messages its trace replays. -/
  log : ModuleUsage.Digest
  deriving TypeName

instance : FromJson UsekeySidecar where
  fromJson? j := do
    let server? := (j.getObjValAs? ModuleUsage.Digest "server").toOption
    let private? := (j.getObjValAs? ModuleUsage.Digest "private").toOption
    let pins ← j.getObjValAs? (Array (SidecarName × Bool)) "pins"
    return {
      localHash := ← j.getObjValAs? Hash "local"
      usage := ← j.getObjValAs? ModuleUsage.Digest "usage"
      olean := ← j.getObjValAs? ModuleUsage.Digest "olean"
      modsys := ← j.getObjValAs? ModuleUsage.Digest "modsys"
      pins := pins.map fun (n, all) => (n.name, all)
      flat := ← j.getObjValAs? Bool "flat"
      closure := ← j.getObjValAs? ModuleUsage.Digest "closure"
      directClosureParts? :=
        (j.getObjValAs? (ModuleUsage.Digest × Array ModuleUsage.Digest) "directClosureParts").toOption
      extra := ← nameDigestPairs (← j.getObjVal? "extra")
      importer := ← j.getObjValAs? ImportHead "importer"
      importerE? := (j.getObjValAs? ImportHead "importerE").toOption
      views := ← j.getObjValAs? ViewsRef "views"
      parts? := do return (← server?, ← private?)
      input? := (j.getObjValAs? Hash "input").toOption
      log := ← j.getObjValAs? ModuleUsage.Digest "log"
    }

/-- The keys of a `.usekey` (`Module.acceptUsekey`), each of which `FromJson UsekeySidecar` reads, or
`parseUsageSidecar` (`version`). -/
def usekeyKeys : Array String := #["closure", "directClosureParts", "extra", "flat", "importer", "importerE", "input",
  "local", "log", "modsys", "olean", "pins", "private", "server", "usage", "version", "views"]

instance : UsageRecordKeys UsekeySidecar where
  known j := onlyKeys usekeyKeys j && (j.getObjVal? "importer").toOption.all (onlyKeys importHeadKeys) &&
    (j.getObjVal? "importerE").toOption.all (onlyKeys importHeadKeys)

/-- The closure of direct import `m` that the key's compile imported (`UsageImport.importedClosures`, sorted by
`Name.quickLt` as Lean writes it). -/
def UsekeySidecar.importedClosure? (key : UsekeySidecar) (m : Name) : Option ModuleUsage.Digest :=
  (key.importer.importedClosures.binSearch (m, ⟨0, 0⟩) (Name.quickLt ·.1 ·.1)).map (·.2)

/--
The bytes of the record at the sidecar path `path` that its pack does not hold (`UsagePack.Read.remote`): the build
service's blob `d`, fetched by its digest (`fetchServiceBlob`), with their digest (`Lean.ModuleUsage.Digest.ofBytes`,
the first 128 bits of the SHA-256 that names the blob). `none` if that digest is not `expected?` (then nothing is
fetched), or, with a line in the log, if the blob cannot be fetched (the build uses no service, the service does not
answer or does not have it) or the bytes fetched are not the blob's: a record that cannot be fetched is absent, so the
module builds normally, and the build goes on.
-/
public def fetchRecord? (path : FilePath) (d : RemoteExec.Digest) (expected? : Option ModuleUsage.Digest) :
    JobM (Option (ByteArray × ModuleUsage.Digest)) := do
  let named := (d.hash.take 32).copy
  if expected?.any (·.hex != named) then return none
  match ← fetchServiceBlob d path with
  | .error why =>
    logVerbose s!"{path}: not fetched from the build service ({why}); reading the record as absent"
    return none
  | .ok bytes =>
    let digest := ModuleUsage.Digest.ofBytes bytes
    unless digest.hex == named && bytes.size == d.size do
      logVerbose s!"{path}: the build service's bytes are not those of {d}; reading the record as absent"
      return none
    return some (bytes, digest)

/--
The bytes of the usage-cutoff record that the sidecar path `path` names (`Lake.UsagePack.readSidecar`: from the
module's pack, or from the file of the layout before packs) with their digest and the stamp of the file they were
read from, if it stands for them (a `.usekey` in a pack: `UsagePack.readPrefixStamped`'s stamp of the pack's path;
otherwise `Lean.ModuleUsage.readFileStamped`'s of the file read), or `none` if it does not exist or its bytes do not
have the digest `expected?` (the `.usage` a `.usekey` was written from). A record that the pack names by the build
service's digest instead of holding it is fetched (`fetchRecord?`), with the stamp of the pack, whose bytes name it,
and is absent if it cannot be. A pack that cannot be read as one (`UsagePack.Read.invalid`, which a pack larger than
`UsagePack.maxWhole` is too) gives `none`, with a warning, so that the module builds normally. Fails if a file exists
but cannot be read for another reason.
-/
def readSidecarBytes? (path : FilePath) (expected? : Option ModuleUsage.Digest) :
    JobM (Option (ByteArray × ModuleUsage.Digest × Option ModuleUsage.FileStamp)) := do
  match (← UsagePack.readSidecar path |>.toBaseIO) with
  | .ok (.found bytes digest stamp?) =>
    return if expected?.any (· != digest) then none else some (bytes, digest, stamp?)
  | .ok (.remote d stamp?) =>
    return (← fetchRecord? path d expected?).map fun (bytes, digest) => (bytes, digest, stamp?)
  | .ok .absent =>
    return none
  | .ok (.invalid pack reason) =>
    logWarning s!"{pack}: not a usage-cutoff pack this Lake can read ({reason}); reading its records as absent"
    return none
  | .error e =>
    error s!"{path}: read failed: {e}"

/-- An entry of `BuildContext.sidecarCache`. -/
abbrev SidecarEntry := Option ModuleUsage.FileStamp × ModuleUsage.Digest × Dynamic

/-- The build's parse of the sidecar at `path`, with the digest of the contents it was parsed from and the current
stamp of the file it is read from (`UsagePack.sidecarStamp`), if that stamp is the one recorded with it
(`BuildContext.sidecarCache`). -/
def stampedSidecar? (path : FilePath) :
    JobM (Option (ModuleUsage.Digest × Dynamic × ModuleUsage.FileStamp)) := do
  let some stamp ← UsagePack.sidecarStamp path | return none
  let shard := (← getBuildContext).sidecarCache.get (hash path)
  let some (some recorded, digest, value) ← shard.atomically (return (← get).find? path) | return none
  return if recorded == stamp then some (digest, value, stamp) else none

/-- Parses the bytes of the usage-cutoff sidecar at `path`: `none` if it has another format version than `version`
(`Lean.ModuleUsage.usageVersion` for a `.usage`, `usekeyVersion` for a `.usekey`; another toolchain wrote it) or a key
this Lake does not read (`UsageRecordKeys`), or, with a warning, if it is not valid, so that the module builds
normally. -/
def parseUsageSidecar (α : Type) [FromJson α] [UsageRecordKeys α] (version : Nat) (path : FilePath)
    (bytes : ByteArray) : JobM (Option α) := do
  match parse with
  | .ok value => return value
  | .error e =>
    logWarning s!"{path}: {e}"
    return none
where
  parse : Except String (Option α) := do
    let some contents := String.fromUTF8? bytes | throw "not UTF-8"
    let j ← Json.parse contents
    let v ← j.getObjValAs? Nat "version"
    if v != version then return none
    unless UsageRecordKeys.known (α := α) j do return none
    some <$> fromJson? (α := α) j

/-- What `parseUsageSidecar.parse` reads from the bytes of a `.usage`, read without the JSON tree where the bytes are
in the layout `Lean.ModuleUsage.writeUsage` writes (`UsageLayout.decode?`). -/
public def UsageSidecar.parse? (bytes : ByteArray) : Except String (Option UsageSidecar) :=
  match UsageLayout.decode? bytes with
  | some r => .ok r
  | none => parseUsageSidecar.parse UsageSidecar ModuleUsage.usageVersion bytes

/--
Reads a usage-cutoff sidecar, as `readUsageSidecar` does, with the stamp of the file its value stands for: the file's
current stamp when the build's parse is reused, else the stamp of the read if it stands for the bytes
(`Lean.ModuleUsage.readFileStamped`). No stamp if the file does not exist or the read's stamp does not stand.
-/
def readUsageSidecarStamped (α : Type) [FromJson α] [TypeName α] [UsageRecordKeys α] (version : Nat) (path : FilePath)
    (expected? : Option ModuleUsage.Digest := none) : JobM (Option α × Option ModuleUsage.FileStamp) := do
  if let some (digest, cached, stamp) ← stampedSidecar? path then
    if expected?.any (· != digest) then return (none, none)
    let some value := cached.get? α | error s!"{path}: cached sidecar has the wrong type"
    return (some value, some stamp)
  let some (bytes, digest, stamp?) ← readSidecarBytes? path expected? | return (none, none)
  (← getBuildContext).sidecarCache.get (hash path) |>.atomically do
    let entries ← getThe (PHashMap FilePath SidecarEntry)
    if let some (_, parsedFrom, cached) := entries.find? path then
      if parsedFrom == digest then
        let some value := cached.get? α | error s!"{path}: cached sidecar has the wrong type"
        modifyThe (PHashMap FilePath SidecarEntry) (·.insert path (stamp?, digest, cached))
        return (some value, stamp?)
    let some value ← parseUsageSidecar α version path bytes | return (none, stamp?)
    modifyThe (PHashMap FilePath SidecarEntry) (·.insert path (stamp?, digest, Dynamic.mk value))
    return (some value, stamp?)

/-- Reads and parses the usage-cutoff sidecar at `path` from its bytes, as `readUsageSidecar` does but without the
build's parse cache (`BuildContext.sidecarCache`): for a reader whose facts must not share the lazy decision's parses
(`Module.eagerFacts`). The bytes, their digest check (`expected?`) and the pack's validation are those of
`readSidecarBytes?`. -/
def readUsageSidecarFresh (α : Type) [FromJson α] [UsageRecordKeys α] (version : Nat) (path : FilePath)
    (expected? : Option ModuleUsage.Digest := none) : JobM (Option α) := do
  let some (bytes, _, _) ← readSidecarBytes? path expected? | return none
  parseUsageSidecar α version path bytes

/--
Reads a usage-cutoff sidecar. Returns `none` if it does not exist, has another format version or a key this Lake does
not read (`parseUsageSidecar`), or its bytes do not have the digest `expected?` (the `.usage` a `.usekey` was written
from). If it exists but is not valid, logs a warning and returns `none`, so the module builds normally. Reuses
the build's parse of the same contents (`BuildContext.sidecarCache`), without reading the file while its stamp is the
one recorded with that parse.
-/
def readUsageSidecar (α : Type) [FromJson α] [TypeName α] [UsageRecordKeys α] (version : Nat) (path : FilePath)
    (expected? : Option ModuleUsage.Digest := none) : JobM (Option α) :=
  return (← readUsageSidecarStamped α version path expected?).1

/-- For the eager run's control `poison-cache` (`Lake.EagerMode.poisonCache`): replaces the build's parse of the
`.usekey` at `path` with the same key recording another `.olean` digest, leaving the file and the stamp recorded with
the parse as they are, so that a reader that reuses the build's parse reads a key the file does not hold. -/
def poisonUsekeyParse (path : FilePath) : JobM Unit := do
  let some key ← readUsageSidecar UsekeySidecar usekeyVersion path | return
  let other : ModuleUsage.Digest := if key.olean == ⟨1, 1⟩ then ⟨2, 2⟩ else ⟨1, 1⟩
  (← getBuildContext).sidecarCache.get (hash path) |>.atomically do
    if let some (stamp?, digest, _) := (← getThe (PHashMap FilePath SidecarEntry)).find? path then
      modifyThe (PHashMap FilePath SidecarEntry) (·.insert path (stamp?, digest, Dynamic.mk {key with olean := other}))

/--
The input hash of the compile that wrote the `.usekey` at `path` (its `input`, which `Module.acceptUsekey` records), if
it exists, has this format version and records one. Reads it as `readUsageSidecar` does, so a key that the cutoff's
check read is not parsed again.
-/
public def usekeyInputHash? (path : FilePath) : JobM (Option Hash) :=
  return (← readUsageSidecar UsekeySidecar usekeyVersion path).bind (·.input?)

/--
The local-input hash and the input hash (`input`, if it records one) of the compile that wrote the `.usekey` at
`path`, if it exists and has this format version, read as `readUsageSidecar` does.
-/
public def usekeyIdentity? (path : FilePath) : JobM (Option (Hash × Option Hash)) :=
  return (← readUsageSidecar UsekeySidecar usekeyVersion path).map fun key => (key.localHash, key.input?)

def parseUsageBytes (path : FilePath) (bytes : ByteArray) (digest : ModuleUsage.Digest) :
    JobM (Option (UsageSidecar × ModuleUsage.Digest)) := do
  match UsageSidecar.parse? bytes with
  | .ok (some usage) => return some (usage, digest)
  | .ok none => return none
  | .error e =>
    logWarning s!"{path}: {e}"
    return none

/--
Reads a module's own `.usage` as `readUsageSidecar` does, but parses it on every read and keeps no parse: only the
module's own checks read all of it, and its importers read its `.usekey` instead (`importUsage?`). Returns it with
the digest of its bytes.
-/
def readOwnUsage (path : FilePath) (expected? : Option ModuleUsage.Digest := none) :
    JobM (Option (UsageSidecar × ModuleUsage.Digest)) := do
  let some (bytes, digest, _) ← readSidecarBytes? path expected? | return none
  parseUsageBytes path bytes digest

/-- A run of a `JobM` action on its own: the entries it logged, and its value or the position in those entries of the
error it threw. -/
public abbrev LoggedRun (β : Type) := Array LogEntry × Except Nat β

/-- Logs the entries of the run `r` and returns its value or throws its error, as running the action again would. -/
def replayRun (r : LoggedRun β) : JobM β := do
  let pos ← getLogPos
  for e in r.1 do logEntry e
  match r.2 with
  | .ok b => return b
  | .error i => throw (⟨pos.val + i⟩ : Log.Pos)

/-- A read of an importee that binds it (`readImportUsage?`), with what it logged. -/
public abbrev ImportRead := LoggedRun (Option (FilePath × BoundView))

/-- The level at which an importer loads an importee, from the importee's artifacts in the importer's `importArts`:
a non-`module` file's (`plain`), a `module` file's `.olean` alone (`exported`), or all its parts (`private`, for
`import all` and for a non-`module` importer). Each level has its own view in the importee's `.usekey`. A `module`
file's entry is told by its IR row (`ImportArtifacts.isModuleSystem`), not by its `.olean.server`: a build hands an
exported-level import its `.olean` alone (class 1, `ImportArtsFor`), and a `.server`-level one its `.olean.server` too,
which reads the exported view. -/
public inductive ImportView where
  | plain
  | exported
  | «private»
  deriving BEq, Inhabited, Repr

public def ImportView.of (arts : ImportArtifacts) : ImportView :=
  if !arts.isModuleSystem then .plain else if arts.oleanPrivate?.isSome then .private else .exported

/-- The files of an importee's outputs whose hashes its key records for the view a read takes, with those hashes: its
`.olean`, and for the private view of a `module` file also its `.olean.server` and `.olean.private`. -/
public abbrev KeyBinding := Array (FilePath × ModuleUsage.Digest)

/-- A read of an importee's sidecars (`readImportSidecars?`) with its `.olean`, and what it logged: the binding of the
importee (`readImportUsage?`) takes it, so that a decision reads each importee's sidecars once. -/
public abbrev SidecarRead := LoggedRun (Option (FilePath × Option (KeyBinding × BoundView)))

/-- A file with its recorded stamp and its pack, kept for the build's stamp sweeps (`observedSince`). -/
public structure ObservedFile where
  path : FilePath
  stamp : ModuleUsage.FileStamp
  /-- The pack of the record named by `path`, or `none` for a non-record path. -/
  pack? : Option FilePath
  deriving Inhabited

/-- A file and its stamp, with its pack computed once from `path` alone, without file access
(`UsagePack.recordPack?`). -/
public def ObservedFile.ofPath (path : FilePath) (stamp : ModuleUsage.FileStamp) : ObservedFile :=
  {path, stamp, pack? := UsagePack.recordPack? path}

/--
What a decision's read of an importee found (`readImports`), kept for the build's later decisions
(`BuildContext.usageFacts`, under `ImportFact.key`): the importer-side sidecar read (`readImportSidecars?`) at `view`
of the importee whose `.olean` is `olean`, from the bytes of `sidecar` (its `.usekey`) under `stamp`, and the files of
its binding that read went on to hash (`readImportUsage?`), each with its stamp and hash. Made only from reads that
logged nothing, threw nothing and stood for their bytes (settled stamps), so a later read of the same files under the
same stamps computes the same values and logs nothing. A decision takes it only if each of its files has its stamp now
(`bindFacts`). What every decision that takes it derives from these fields is computed once, when the record is made
(`ImportFact.make`): its files with their stamps and their packs, its binding and its `.usage` path.
-/
public structure ImportFact where
  olean : FilePath
  view : ImportView
  sidecar : FilePath
  stamp : ModuleUsage.FileStamp
  read? : Option (KeyBinding × BoundView)
  hashed : Array (FilePath × ModuleUsage.FileStamp × ModuleUsage.Digest)
  /-- When a check of this build last saw every file of the record with the recorded stamp (`observedSince`). -/
  observed : ModuleUsage.ObservedAt
  /-- The files of the record with the stamps it was read under: `sidecar`, and those of `hashed`. -/
  files : Array ObservedFile
  /-- The binding that `readImportUsage?` computes from `read?` (`ImportFact.bindingOf`). -/
  binding : Option (Option (FilePath × BoundView))
  /-- The importee's `.usage` (`olean` with the extension `usage`), whose view a binding freezes. -/
  usageFile : FilePath
  deriving TypeName

/-- The name `BuildContext.usageFacts` keeps the record of module `m`'s read at `view` under: `m` itself, or for the
private view `m` with a number component, which no module name has (`modToFilePath`). -/
@[inline] public def ImportFact.key (m : Name) (view : ImportView) : Name :=
  if view == .private then .num m 1 else m

/-- The hashes of a `module` file's artifacts (`paths`, its `ImportArtifacts.toArrays` flattened, its `.olean` first)
that a decision's `modsysHash` read, each with the stamp it was read under and its pack (`files`), kept for the
build's later decisions as `ImportFact`s are. -/
public structure ArtsFact where
  paths : Array FilePath
  stamps : Array ModuleUsage.FileStamp
  digests : Array ModuleUsage.Digest
  files : Array ObservedFile := paths.zipWith ObservedFile.ofPath stamps
  /-- As `ImportFact.observed`. -/
  observed : ModuleUsage.ObservedAt
  deriving TypeName

/-- One import of a module's header, in header order, as the usage cutoff's seal walk reads it
(`UsageDecide.sealBreach?`). -/
public structure UsageDecide.Edge where
  module : Name
  /-- `import all` (`some true`): the seal walk follows these edges. `none` if the caller does not know the flag, as the
  gate's input today gives none; the walk then follows the edge too, so it fails closed, and its reason says so. -/
  importAll : Option Bool
  /-- A module the build compiles (Lake: `findModule?`). -/
  workspace : Bool
  deriving Inhabited, BEq, Repr

/-- The edge of a header import as Lake reads it. -/
public def UsageDecide.Edge.ofModuleImport (i : ModuleImport) : UsageDecide.Edge :=
  {module := i.module, importAll := some i.importAll, workspace := i.module?.isSome}

/-- The imports of `edges` that are workspace modules, sorted by `Name.quickLt`, each once
(`UsageDecide.Facts.directModules`). -/
public def UsageDecide.directModulesOf (edges : Array UsageDecide.Edge) : Array Name :=
  edges.filter (·.workspace) |>.map (·.module) |>.qsort Name.quickLt |>.eraseReps

/-- The closure parts (`UsageSidecar.closureParts`: order digest, table-part digests) of the modules `mods`, folded
part by part, each with the module's name: the order digests into one, and each table part's digests into one, so that
two folds over the same modules differ in a part exactly when some module's digest of that part differs (LINUX-4034).
Lake's `.usekey` records the fold over `UsageDecide.Facts.directModules` as the compile imported them
(`UsekeySidecar.directClosureParts?`), and `UsageDecide.closureCause` compares it with the fold over their current
records. `none` if a module has no parts, or table parts other than `ModuleUsage.tableParts`'s. -/
public def UsageDecide.foldClosureParts (mods : Array Name)
    (parts : Name → Option (ModuleUsage.Digest × Array ModuleUsage.Digest)) :
    Option (ModuleUsage.Digest × Array ModuleUsage.Digest) := Id.run do
  let n := ModuleUsage.tableParts.size
  let mut order := ({} : ModuleUsage.Enc).nat mods.size
  let mut tables : Array ModuleUsage.Enc := Array.replicate n (({} : ModuleUsage.Enc).nat mods.size)
  for mm in mods do
    let some (o, ts) := parts mm | return none
    unless ts.size == n do return none
    order := order.name mm |>.digest o
    for k in [0:n] do
      tables := tables.modify k (·.name mm |>.digest ts[k]!)
  return some (order.finish, tables.map (·.finish))

/-- What a module's import data gives its importers, constant for the build (`BuildContext.usageFacts`): its
artifacts at the private level (`ModuleMetaExportInfo.allArts`), its imports that are workspace modules, the names of
the others, its header's imports as edges (`UsageDecide.Edge`), and whether its name is a workspace module
(`findModule?`). -/
public structure ModuleCell where
  allArts : ImportArtifacts
  children : Array Module
  outside : Array Name
  edges : Array UsageDecide.Edge
  findable : Bool
  deriving TypeName

/-- A module of a decision's closure (`importArts`), as every closure-wide check of the decision walks it
(`ClosureView`): its artifacts, its cell (`ModuleCell`) if the build had one when the view was made, whether it is a
workspace module (`findModule?`: its cell's answer, else `findModule?`'s), and its position in the closure. -/
public structure ClosureEntry where
  name : Name
  arts : ImportArtifacts
  cell? : Option ModuleCell
  findable : Bool
  index : Nat

/-- A decision's closure (`importArts`) in its order, as every closure-wide check of the decision walks it: its
modules (`entries`) and their names (`keyed`: `importUsage?` reads their fields from their `.usekey`). The closure, the
build's cells and `findModule?` do not change during a build, so a decision makes it once (`ContentHashes.view`). -/
public structure ClosureView where
  entries : Array ClosureEntry
  keyed : Array Name

/-- A decision's bindings (`ContentHashes.imports`) of the keyed modules of its view (`ClosureView.keyed`), in order
(`boundKeyed`): a check reads them only through `KeyedBindings.usage?` and `KeyedBindings.now`. -/
public structure KeyedBindings where
  bound : Array (Option ImportRead)

/-- What a decision keeps of its closure (`ContentHashes.view`): the closure it describes (`importArts`, by identity),
its view, and the bindings of the view's `keyed` modules, once they were all bound (`boundKeyed`). -/
public structure ViewCache where
  importArts : NameMap ImportArtifacts
  view : ClosureView
  bound? : Option KeyedBindings := none

/--
What one module's decision before its build has read: its same-tree check (`Module.usageVerdict` of its own
outputs) and the check of each cached compile the usage index offers (`Module.restoreFromUsageIndex?`), so that the
decision reads each file once and every `importUsage?` binding in it, in every candidate's check, is to the same
bytes, also in the checks' parallel tasks (`parallelRuns`), which share it. Another module's decision, and
`Module.acceptUsekey` after the module's own compile, never reuse it: another workspace's build can rebuild a shared
dependency between two decisions. Across decisions, a file's hash is reused only while its stamp shows its bytes
unchanged (`BuildContext.fileDigests`), and a closure module's records only while each of their files has the stamp
they were read under (`BuildContext.usageFacts`, `bindFacts`). What a build keeps across modules, its views of
importees (`UsageView`), is frozen at their first read and may be stale: only the usage index's pre-filter reads them
(`usagePrefilter`), and it only rejects, so a stale view can cost a miss but never a restore, since the check that
accepts reads the files again.

The file hashes are split into 256 shards by the path's hash (`Shards`): the tasks hash about every file of the
closure, and one mutex for all of them is contended. A shard is persistent, because the tasks share it:
an insert into a hash map that other threads can reach copies the whole map.
-/
public structure ContentHashes where
  /-- Each file's hash, with the stamp it was read under if that stood for the bytes. -/
  shards : Shards 256 (PHashMap FilePath (ModuleUsage.Digest × Option ModuleUsage.FileStamp))
  /-- The read of each importee that binds it (`importUsage?`). -/
  imports : IO.Ref (Std.HashMap Name ImportRead)
  /-- The read of each importee's sidecars that its binding takes (`readImports`), with the stamp of the sidecar its
  value stands for. -/
  sidecarReads : IO.Ref (Std.HashMap Name (SidecarRead × Option ModuleUsage.FileStamp))
  /-- The importees the decision took from the build's earlier reads (`bindFacts`), for their bindings. -/
  facts : IO.Ref (Std.HashMap Name ImportFact)
  /-- The `module` files whose artifact hashes the decision took from the build's earlier reads (`bindArts`). -/
  arts : IO.Ref (Std.HashMap Name ArtsFact)
  /-- The hash of each file the decision took from those reads: an importee's `.olean`, a `module` file's artifacts.
  `ContentHashes.find?` prefers it. A path can also be in `shards` when two parallel passes of one decision raced to
  bind it; both digests then stood for the same bytes, and later readers take this one. -/
  taken : IO.Ref (Std.HashMap FilePath ModuleUsage.Digest)
  /-- The decision's `closureHash` with no `importedClosures?`, once computed: it folds bound reads, so it is the same
  for every check of the decision, which the usage index's pre-filter uses (`usagePrefilter`). -/
  closure : IO.Ref (Option (Option ModuleUsage.Digest))
  /-- A direct import whose closure the decision found changed, with its bound closure (`changedDirectImport?`): the
  pre-filter rejects a candidate whose key records another closure for it (`usagePrefilter`). -/
  changedImport : IO.Ref (Option (Name × Option ModuleUsage.Digest))
  /-- The decision's view of its closure and its bindings of the view's modules (`ViewCache`), once made
  (`ContentHashes.closureView`, `boundKeyed`). -/
  view : IO.Ref (Option ViewCache)
  /-- How many times the decision asked for an importee's whole view (`importView?`, `importUsageE?`), how many of
  those read it (`BoundView.full?`), and the importees asked for: `Module.usageVerdict` reports them. -/
  viewQueries : IO.Ref Nat
  viewReads : IO.Ref Nat
  viewNames : IO.Ref NameSet
  /-- The whole importer view of each importee the decision read (`importView?`), and of each `module` file's exported
  level (`importUsageE?`): a decision queries an importee's view once per name and closure entry it checks, and the
  binding, and so the view, is the same each time. -/
  wholeViews : IO.Ref (Std.HashMap Name (Option (FilePath × UsageImport)))
  wholeViewsE : IO.Ref (Std.HashMap Name (Option UsageImport))
  /-- The decision's start (`Lean.ModuleUsage.monoNow`): it takes a record only after each of its files was seen with
  the recorded stamp after this (`observedSince`). -/
  t0 : UInt64

/-- An empty `ContentHashes`, for one decision. -/
public def ContentHashes.new : BaseIO ContentHashes :=
  return {
    shards := ← Shards.new 256 {}
    imports := ← IO.mkRef {}
    sidecarReads := ← IO.mkRef {}
    facts := ← IO.mkRef {}
    arts := ← IO.mkRef {}
    taken := ← IO.mkRef {}
    closure := ← IO.mkRef none
    changedImport := ← IO.mkRef none
    view := ← IO.mkRef none
    viewQueries := ← IO.mkRef 0
    viewReads := ← IO.mkRef 0
    viewNames := ← IO.mkRef {}
    wholeViews := ← IO.mkRef {}
    wholeViewsE := ← IO.mkRef {}
    t0 := ← ModuleUsage.monoNow
  }

/-- The hash the decision took or recorded for `file`, if any, with the stamp it was read under if the decision read
it (`ContentHashes.shards`) and that stood for the bytes. -/
def ContentHashes.findStamped? (hashes : ContentHashes) (file : FilePath) :
    BaseIO (Option (ModuleUsage.Digest × Option ModuleUsage.FileStamp)) := do
  if let some d := (← hashes.taken.get)[file]? then return some (d, none)
  (hashes.shards.get (Hashable.hash file)).atomically (return (← get).find? file)

/-- The hash the decision took or recorded for `file`, if any. -/
public def ContentHashes.find? (hashes : ContentHashes) (file : FilePath) : BaseIO (Option ModuleUsage.Digest) :=
  return (← hashes.findStamped? file).map (·.1)

/--
Records `hash` for `file`, read under `stamp?`, unless the decision took or recorded a hash for it first, and returns
the one it holds. A path has one shard, and the first insert under that shard's mutex wins, so every task of the
decision gets one hash for each path.
-/
public def ContentHashes.record (hashes : ContentHashes) (file : FilePath) (hash : ModuleUsage.Digest)
    (stamp? : Option ModuleUsage.FileStamp) : BaseIO (ModuleUsage.Digest × Option ModuleUsage.FileStamp) := do
  if let some d := (← hashes.taken.get)[file]? then return (d, none)
  (hashes.shards.get (Hashable.hash file)).atomically <| modifyGet fun all => match all.find? file with
    | some first => (first, all)
    | none => ((hash, stamp?), all.insert file (hash, stamp?))

/-- Appends a record of `file`'s digest under `stamp` to the workspace's stamped digest log (`DigestLogState`), one
`write` per record; after a failure to open it, the build appends nothing more. -/
def appendDigestLog (log : DigestLogState) (file : FilePath) (stamp : ModuleUsage.FileStamp)
    (digest : ModuleUsage.Digest) : BaseIO Unit := do
  let some path := log.file? | return
  -- after the read, which can write the log again (`loadDigestLog`)
  discard <| IO.wait log.loaded
  log.handle.atomically do
    let h? ← match (← get) with
      | some h? => pure h?
      | none =>
        let h? := (← (IO.FS.Handle.mk path .append).toBaseIO).toOption
        set (some h?)
        pure h?
    let some h := h? | return
    if (← (do h.write (DigestLog.encode file stamp digest); h.flush : IO Unit).toBaseIO) matches .error _ then
      set (some (none : Option IO.FS.Handle))

/--
The hash of `file`'s current bytes (`Lean.ModuleUsage.fileDigest`, 128 bits), never read from a
`.hash` file: an `.olean` rewritten behind Lake's back (e.g., by `lean -o`) keeps its old `.hash`,
and a usage-cutoff decision must see the new bytes. Taken from an earlier decision of the build, or from the
workspace's stamped digest log that earlier Lake processes wrote (`BuildContext.digestLog`), only if the file's stamp
(`Lean.ModuleUsage.fileStamp`: device, inode, size, modification and status-change times, and kind, the fields the
identity of an import compares, `ModuleReads.stateOf`) is the one recorded when those bytes were read
(`BuildContext.fileDigests`); each reuse stats the file. A hash
computed here under a settled stamp goes to the build's memo, and to the log only if the stamp's file system sets
status-change times itself (`Lean.ModuleUsage.stampsFine`, with a nonzero nanosecond field): on others (NFS, FUSE such
as sshfs, which copies the modification time) a stamp can stay while the bytes change, or look older than the server's
file, across processes.
-/
def stampedDigestStamped (file : FilePath) : JobM (ModuleUsage.Digest × Option ModuleUsage.FileStamp) := do
  let ctx ← getBuildContext
  let memo := ctx.fileDigests.get (Hashable.hash file)
  if let some stamp ← ModuleUsage.fileStamp file then
    if let some (recorded, hash) ← memo.atomically (return (← get).find? file) then
      if recorded == stamp then return (hash, some stamp)
    if let some (recorded, hash) := ctx.digestLog.loaded.get[file]? then
      if recorded == stamp then
        memo.atomically (modify (·.insert file (stamp, hash)))
        return (hash, some stamp)
  let (hash, stamp?) ← ModuleUsage.fileDigestStamped file
  if let some stamp := stamp? then
    memo.atomically (modify (·.insert file (stamp, hash)))
    if ctx.digestLog.file?.isSome && stamp.ctimeNsec != 0 then
      if (← ModuleUsage.stampsFine file) then appendDigestLog ctx.digestLog file stamp hash
  return (hash, stamp?)

@[inherit_doc stampedDigestStamped]
def stampedDigest (file : FilePath) : JobM ModuleUsage.Digest :=
  return (← stampedDigestStamped file).1

/--
The hash of `file`'s bytes (`stampedDigest`) for one decision (`hashes`): the one the decision took from the build's
earlier reads (`ContentHashes.taken`), else the first one a task of the decision records (`ContentHashes.record`),
with the stamp it was read under if that stood for the bytes.
-/
def contentHashStamped (hashes : ContentHashes) (file : FilePath) :
    JobM (ModuleUsage.Digest × Option ModuleUsage.FileStamp) := do
  if let some r ← hashes.findStamped? file then return r
  let (hash, stamp?) ← stampedDigestStamped file
  hashes.record file hash stamp?

@[inherit_doc contentHashStamped]
def contentHash (hashes : ContentHashes) (file : FilePath) : JobM ModuleUsage.Digest :=
  return (← contentHashStamped hashes file).1

/-- The fewest elements `parallelRuns` gives a task. -/
def minRunsPerTask : Nat := 64

/--
Runs `x`, a usage-cutoff check, key write or closure read before a compile (`usekeyBefore`), counted in
`BuildContext.usageCutoffInFlight`. The count goes down on every exit path: a return, an error, or the end of a
cancelled job's run.
-/
@[inline] def countedInFlight (x : JobM α) : JobM α := do
  let inFlight := (← getBuildContext).usageCutoffInFlight
  inFlight.modify (· + 1)
  try x finally inFlight.modify (· - 1)

/--
The file that `LAKE_STEP_TIMES` names, opened for appending when the process starts; `none` when the variable is not
set or the file cannot be opened. `timedStep` appends a line to it for each step of a module's job that it times, for
measurements of what each step costs (the usage cutoff's steps among them).
-/
builtin_initialize stepTimesHandle : Option IO.FS.Handle ← do
  let some path := (← IO.getEnv "LAKE_STEP_TIMES").filter (!·.isEmpty) | return none
  try return some (← IO.FS.Handle.mk path .append) catch _ => return none

builtin_initialize stepTimesLock : Std.Mutex Unit ← Std.Mutex.new ()

/-- Whether `LAKE_STEP_TIMES` is on (`stepTimesHandle`). -/
public def stepTimesOn : Bool := stepTimesHandle.isSome

/-- The clock `timedStep` reads (`IO.monoNanosNow`) with `LAKE_STEP_TIMES` set, else `0` without reading it: the start
of a step that `noteStepSince` times. -/
public def stepClock : BaseIO Nat := if stepTimesHandle.isSome then IO.monoNanosNow else pure 0

/-- Appends `line` to the `LAKE_STEP_TIMES` file, if there is one, as one write under `stepTimesLock`. -/
def writeStepLine (line : String) : BaseIO Unit := do
  let some h := stepTimesHandle | return
  discard <| (stepTimesLock.atomically (m := IO) do h.putStr line; h.flush).toBaseIO

/--
Runs `x`, the step `step` of module `mod`'s job. With `LAKE_STEP_TIMES` set (`stepTimesHandle`), appends the line
`MODULE STEP START_NS WALL_NS CPU_NS`: when the step started (`IO.monoNanosNow`), how long it took, and the CPU time of
the thread that ran it (`IO.threadCpuNanosNow`), which leaves out the tasks it waited for. A step that throws writes no
line.
-/
public def timedStep (mod : Name) (step : String) (x : JobM α) : JobM α := do
  unless stepTimesHandle.isSome do return ← x
  let w0 ← IO.monoNanosNow
  let c0 ← IO.threadCpuNanosNow
  let a ← x
  let w1 ← IO.monoNanosNow
  let c1 ← IO.threadCpuNanosNow
  writeStepLine s!"{mod} {step} {w0} {w1 - w0} {c1 - c0}\n"
  return a

/-- With `LAKE_STEP_TIMES` set, appends the line `MODULE STEP = N` (`timedStep`): a count that goes with module `mod`'s
steps, such as the size of its closure. `n` is computed only then. -/
public def noteStepCount (mod : Name) (step : String) (n : Unit → Nat) : BaseIO Unit := do
  unless stepTimesHandle.isSome do return
  writeStepLine s!"{mod} {step} = {n ()}\n"

/-- With `LAKE_STEP_TIMES` set, appends the line `timedStep` writes for the step `step` of module `mod`'s job that
started at `start` (`stepClock`) and ends now, with no CPU time: for a step that is not one action, such as a loop. -/
public def noteStepSince (mod : Name) (step : String) (start : Nat) : BaseIO Unit := do
  unless stepTimesHandle.isSome do return
  writeStepLine s!"{mod} {step} {start} {(← IO.monoNanosNow) - start} 0\n"

/-- With `LAKE_STEP_TIMES` set, appends the line `- STEP START_NS WALL_NS 0 COUNT...` (`timedStep`) of a step of no one
module's job that started at `start` (`stepClock`) and ends now, with counts of what it did. -/
public def noteStepCounts (step : String) (start : Nat) (counts : List Nat) : BaseIO Unit := do
  unless stepTimesHandle.isSome do return
  writeStepLine s!"- {step} {start} {(← IO.monoNanosNow) - start} 0 {" ".intercalate (counts.map toString)}\n"

/--
How many tasks one usage-cutoff check, key write or closure read before a compile may spawn for its reads:
`LAKE_USAGE_CUTOFF_READ_TASKS` if set (`Lake.Env.usageCutoffReadTasks?`), else twice the hardware threads shared by
those that run now (`BuildContext.usageCutoffInFlight`). At least 1, so that a slice is never empty and the count of
slices is never a division by zero.
-/
def usageCutoffReadTasks : JobM Nat := do
  if let some n := (← getLakeEnv).usageCutoffReadTasks? then return max 1 n
  let threads := 2 * max 1 (System.Platform.Internal.getHardwareConcurrency ()).toNat
  return max 1 (threads / max 1 (← (← getBuildContext).usageCutoffInFlight.get))

/-- Runs `x` on its own: the entries it logged, and its value or the position in those entries of the error it threw
(`LoggedRun`), which `replayRun` logs and returns or throws. -/
def loggedRun (x : JobM β) : JobM (LoggedRun β) :=
  JobM.ofFn fun fetch pkg? stack store ctx s => do
    return .ok (match ← x.toFn fetch pkg? stack store ctx {} with
      | .ok b s' => (s'.log.entries, .ok b)
      | .error e s' => (s'.log.entries, .error e.val)) s

/-- With `LAKE_STEP_TIMES`, a line for the tasks a check ran in parallel (`parallelRuns`, `parallelMap`), which the
timed step that waited for them does not count: `- STEP START WALL CPU N`, the CPU time of all the tasks' threads and
the number of elements. -/
def noteParallel (step : String) (start cpu n : Nat) : BaseIO Unit := do
  unless stepTimesHandle.isSome do return
  writeStepLine s!"- {step} {start} {(← IO.monoNanosNow) - start} {cpu} {n}\n"

/--
Runs `f` on each element of `xs` on its own (`LoggedRun`), so that the caller replays the runs it needs, in order
(`replayRun`). Up to `usageCutoffReadTasks` tasks take slices of `xs`; with one, the runs are serial.

A check alone in a build, or one of a few, is on the build's critical path, and its reads in tasks use idle cores. A
round of a large workspace runs hundreds of checks at once, each its own job, so the reads already use every core,
and a check's own tasks only add traffic on the Lean runtime's task manager and on Lake's build-wide maps. Measured on
the Linux tree on 96 cores: a round that checks 13,000 modules takes 100-125 s of wall time with serial reads against
125-143 s with a task per 64 modules, and a round that rebuilds 1-3 modules 23-31 s serial against 13-17 s.
-/
def parallelRuns (xs : Array α) (f : α → JobM β) : JobM (Array (LoggedRun β)) := do
  let tasks ← usageCutoffReadTasks
  JobM.ofFn fun fetch pkg? stack store ctx s => do
    let run (x : α) : BaseIO (LoggedRun β) := do
      return match ← (f x).toFn fetch pkg? stack store ctx {} with
        | .ok b s' => (s'.log.entries, .ok b)
        | .error e s' => (s'.log.entries, .error e.val)
    let size := max minRunsPerTask ((xs.size + tasks - 1) / tasks)
    if xs.size ≤ size then
      return .ok (← xs.mapM run) s
    let start ← stepClock
    let chunks ← (Array.range ((xs.size + size - 1) / size)).mapM fun i => BaseIO.asTask do
      let c0 ← if stepTimesHandle.isSome then IO.threadCpuNanosNow else pure 0
      let r ← (xs.extract (i * size) ((i + 1) * size)).mapM run
      return (r, (← if stepTimesHandle.isSome then IO.threadCpuNanosNow else pure 0) - c0)
    let mut runs := Array.mkEmpty xs.size
    let mut cpu := 0
    for chunk in chunks do
      let (r, c) ← IO.wait chunk
      runs := runs ++ r
      cpu := cpu + c
    noteParallel "parallelRuns" start cpu xs.size
    return .ok runs s

/--
`f` of each element of `xs`, in order, for reads that log nothing and throw nothing: in up to `usageCutoffReadTasks`
tasks that take slices of `xs`, as `parallelRuns` slices, but with no `JobM` run per element.
-/
def parallelMap (xs : Array α) (f : α → BaseIO β) : JobM (Array β) := do
  let tasks ← usageCutoffReadTasks
  let size := max minRunsPerTask ((xs.size + tasks - 1) / tasks)
  if xs.size ≤ size then return ← xs.mapM fun x => f x
  let start ← stepClock
  let chunks ← (Array.range ((xs.size + size - 1) / size)).mapM fun i => BaseIO.asTask do
    let c0 ← if stepTimesHandle.isSome then IO.threadCpuNanosNow else pure 0
    let r ← (xs.extract (i * size) ((i + 1) * size)).mapM f
    return (r, (← if stepTimesHandle.isSome then IO.threadCpuNanosNow else pure 0) - c0)
  let mut out := Array.mkEmpty xs.size
  let mut cpu := 0
  for chunk in chunks do
    let (r, c) ← IO.wait chunk
    out := out ++ r
    cpu := cpu + c
  noteParallel "parallelMap" start cpu xs.size
  return out

/-- Whether the checks log which closure records they took: with `LAKE_USAGE_CUTOFF_TRACE`
(`Lake.Env.logUsageCutoffRecords`) and `-v` only, for the usage-cutoff tests, which match these lines. -/
public def logsUsageCutoffRecords : JobM Bool :=
  return (← getLakeEnv).logUsageCutoffRecords && (← getIsVerbose)

/-- The build's reads of closures (`BuildContext.usageFacts`) as they are now: a pass of a decision takes one snapshot
and looks its records up in it without a lock. -/
public def usageFactsSnapshot [Monad m] [MonadBuild m] [MonadLiftT BaseIO m] : m UsageFacts := do
  let ctx ← getBuildContext
  let s ← (ctx.usageFacts.atomically get : BaseIO UsageFacts)
  return s

@[inline] def UsageFacts.importFact? (s : UsageFacts) (m : Name) : Option ImportFact :=
  (s.imports.find? m).bind (·.get? ImportFact)

@[inline] def UsageFacts.artsFact? (s : UsageFacts) (m : Name) (paths : Nat) : Option ArtsFact :=
  (s.arts.find? (m, paths)).bind (·.get? ArtsFact)

@[inline] public def UsageFacts.cell? (s : UsageFacts) (m : Name) : Option ModuleCell :=
  (s.cells.find? m).bind (·.get? ModuleCell)

/--
A closure module's binding at one level (`view`) as this build's first read of it gave it (`BuildContext.usageMemo`,
under `ImportFact.key`): the `.olean` it binds and the artifacts it was read from (`paths`, the module's
`ImportArtifacts.toArrays` flattened), the files the binding hashed with their hashes (`KeyBinding`), and the binding
(`readImportUsage?`). Made only from a read that logged nothing and threw nothing, so that a check that takes it logs
what the read logged: nothing.
-/
public structure MemoBinding where
  olean : FilePath
  view : ImportView
  paths : Array FilePath
  hashed : Array (FilePath × ModuleUsage.Digest)
  binding : Option (FilePath × BoundView)
  deriving TypeName

/-- A `module` file's artifact hashes (`modsysHash`) as this build's first read of them gave them
(`BuildContext.usageMemo`), with the paths they are of. -/
public structure MemoArts where
  paths : Array FilePath
  digests : Array ModuleUsage.Digest
  deriving TypeName

/--
The verdict on the closure of a module (its imports, transitively; `BuildContext.usageMemo`) that this build made in
its memo's generation `generation`, from bindings the memo held, at the levels a non-`module` importer loads them at
(`memoRoots?`): whether a module of it inside the root package's directory (`memoInWorkspace?`) has no binding
(`untrusted`, `untrustedClosureModules`), and the modules of it outside that directory (`outside`), which each check
binds itself.
-/
public structure ClosureVerdict where
  generation : Nat
  untrusted : Bool
  outside : Array Name
  deriving TypeName

/-- `LAKE_USAGE_CUTOFF_MEMO=0` turns the build's memo of closure modules inside the workspace off
(`BuildContext.usageMemo`): each check then reads every closure module as before the memo. -/
builtin_initialize usageMemoOff : Bool ← return (← IO.getEnv "LAKE_USAGE_CUTOFF_MEMO") == some "0"

/-- Whether the build's memo of closure modules inside the workspace is on (`usageMemoOff`). -/
@[inline] def usageMemoOn : Bool := !usageMemoOff

/--
A planted defect for the test of the memo's boundary (`tests/lake/tests/usageCutoffMemo`), never set in a real build:
with `LAKE_USAGE_MEMO_PLANT` naming a directory, each binding and artifact hashes that the memo keeps
(`keepMemoBinding`, `keepMemoArts`) also keep a copy of the files they were read from (`DIR/<module>/`), the first time
only, and every read of those files, in this build and in every later one with the same setting, reads the copies in
their place (`plantedArts`): a memo kept across builds. The test's check of the next build must fail on this Lake.
-/
builtin_initialize usageMemoPlant : Option FilePath ←
  return ((← IO.getEnv "LAKE_USAGE_MEMO_PLANT").filter (!·.isEmpty)).map FilePath.mk

/-- The files beside a module's `.olean` that a binding of it reads (`readImportSidecarsOf?`). -/
def plantedRecordExts : Array String := #["usepack", "usekey", "usebind", "usage", "usage.private", "resolved"]

/-- Under the planted defect (`usageMemoPlant`), `importArts` with each artifact of each module of `mods` (all of
them, with `mods` empty) that has a copy replaced by the copy. -/
def plantedArts (importArts : NameMap ImportArtifacts) (mods : Array Name := #[]) :
    BaseIO (NameMap ImportArtifacts) := do
  let some dir := usageMemoPlant | return importArts
  let mods := if mods.isEmpty then importArts.toArray.map (·.1) else mods
  let mut arts := importArts
  for m in mods do
    let some a := arts.find? m | continue
    let toArrays ← a.toArrays.mapM (·.mapM fun p => do
      let copy := dir / m.toString / (p.fileName.getD "")
      return if (← copy.pathExists) then copy else p)
    arts := arts.insert m (.ofArrays toArrays)
  return arts

/-- Under the planted defect (`usageMemoPlant`), copies each of `files`, module `m`'s, into `DIR/<module>/`, unless a
copy of it is there. -/
def plantCopy (m : Name) (files : Array FilePath) : IO Unit := do
  let some dir := usageMemoPlant | return
  let into := dir / m.toString
  IO.FS.createDirAll into
  for file in files do
    let copy := into / (file.fileName.getD "")
    if (← file.pathExists) && !(← copy.pathExists) then
      IO.FS.writeBinFile copy (← IO.FS.readBinFile file)

/-- The build's memo (`BuildContext.usageMemo`) as it is now. -/
def usageMemoSnapshot : JobM UsageBindingMemo := do
  (← getBuildContext).usageMemo.atomically get

/--
Whether workspace module `m` is of a package whose directory and whose `.olean` directory (`Package.leanLibDir`) lie
under the root package's directory (`BuildContext.usageMemo`); `.lake/packages` is under it. `false` for a name that is
no workspace module, and for a package elsewhere, such as a path dependency outside the root: each check binds its
modules itself. Each package is judged once per build, from the real paths of the directories.
-/
def memoInWorkspace? (m : Name) : JobM Bool := do
  let some mod ← findModule? m | return false
  let key := mod.pkg.keyName
  let ctx ← getBuildContext
  if let some inside := (← ctx.usageMemo.atomically get).packages.find? key then return inside
  let ws ← getWorkspace
  let under (root dir : FilePath) : BaseIO (Option Bool) := do
    let .ok root ← (IO.FS.realPath root).toBaseIO | return none
    let .ok dir ← (IO.FS.realPath dir).toBaseIO | return none
    let root := root.toString
    let dir := dir.toString
    return some (dir == root || dir.startsWith (root.push System.FilePath.pathSeparator))
  -- a directory that cannot be resolved yet is judged again at the next binding
  let some pkgInside ← under ws.root.dir mod.pkg.dir | return false
  let some libInside ← under ws.root.dir mod.pkg.leanLibDir | return false
  let inside := pkgInside && libInside
  ctx.usageMemo.atomically (modify fun s => {s with packages := s.packages.insert key inside})
  return inside

/--
Drops module `m`'s entries from the build's memo (`BuildContext.usageMemo`), at every level, and every closure verdict
if it had any: called around each write of the module's outputs or records by this Lake (its own job: a compile, the
build service's outputs, a kept accept, a restore from the cache or an archive; a promotion), so that no check of the
rest of the build takes what was read before. A read that began before the drop is not kept (`UsageBindingMemo.writes`).
-/
public def dropUsageMemo (m : Name) : JobM Unit := do
  unless usageMemoOn do return
  let dropped ← (← getBuildContext).usageMemo.atomically do
    let s ← get
    let keys := #[ImportFact.key m .plain, ImportFact.key m .private]
    let had := keys.any s.bindings.contains || s.arts.contains m
    set {s with
      writes := s.writes.insert m (s.writes.findD m 0 + 1)
      bindings := keys.foldl (·.erase ·) s.bindings
      arts := s.arts.erase m
      verdicts := if had then {} else s.verdicts
      generation := if had then s.generation + 1 else s.generation}
    return had
  if dropped && (← logsUsageCutoffRecords) then logVerbose s!"usage cutoff: memo drop {m}"

/-- Runs `x`, which writes module `m`'s outputs or records, with `m`'s entries dropped from the build's memo before
and after it, also when it throws (`dropUsageMemo`). -/
public def withUsageMemoDropped (m : Name) (x : JobM α) : JobM α := do
  dropUsageMemo m
  tryFinally x (dropUsageMemo m)

/-- Keeps `b` as module `m`'s binding at its level for the rest of the build (`BuildContext.usageMemo`), if `m` is
inside the root package's directory (`memoInWorkspace?`) and this Lake wrote none of its outputs or records since
`before`, the memo as it was when the read began. -/
def keepMemoBinding (before : UsageBindingMemo) (m : Name) (b : MemoBinding) : JobM Unit := do
  unless ← memoInWorkspace? m do return
  let kept ← (← getBuildContext).usageMemo.atomically do
    let s ← get
    unless s.writes.findD m 0 == before.writes.findD m 0 do return false
    set {s with bindings := s.bindings.insert (ImportFact.key m b.view) (Dynamic.mk b)}
    return true
  unless kept do return
  discard <| (plantCopy m (b.paths ++ plantedRecordExts.map b.olean.withExtension)).toBaseIO
  if ← logsUsageCutoffRecords then logVerbose s!"usage cutoff: memo bind {m}"

/-- Keeps the artifact hashes `a` of each `module` file `m` of `arts` for the rest of the build
(`BuildContext.usageMemo`), as `keepMemoBinding` keeps a binding: if `m` is inside the root package's directory and
this Lake wrote none of its outputs or records since `before`. -/
def keepMemoArts (before : UsageBindingMemo) (arts : Array (Name × MemoArts)) : JobM Unit := do
  let mut inside := #[]
  for (m, a) in arts do
    if ← memoInWorkspace? m then inside := inside.push (m, a)
  if inside.isEmpty then return
  let kept ← (← getBuildContext).usageMemo.atomically do
    let mut s ← get
    let mut kept := #[]
    for (m, a) in inside do
      unless s.writes.findD m 0 == before.writes.findD m 0 do continue
      s := {s with arts := s.arts.insert m (Dynamic.mk a)}
      kept := kept.push (m, a)
    set s
    return kept
  for (m, a) in kept do
    discard <| (plantCopy m a.paths).toBaseIO
  if ← logsUsageCutoffRecords then
    for (m, _) in kept do logVerbose s!"usage cutoff: memo arts {m}"

/-- What a pass read that the build's later passes may take (`publishFacts`), and how many records it took from
earlier reads or read again. -/
public structure FactBatch where
  imports : Array (Name × ImportFact) := #[]
  arts : Array ((Name × Nat) × ArtsFact) := #[]
  cells : Array (Name × ModuleCell) := #[]
  frozen : Array FilePath := #[]
  taken : Nat := 0
  read : Nat := 0
  artsTaken : Nat := 0
  artsRead : Nat := 0

/-- Adds `b` to the build's reads (`BuildContext.usageFacts`) in one update: a record replaces the one it has for the
same module, whatever file state each describes, since a decision takes a record only after it checked each file's
stamp. -/
public def publishFacts [Monad m] [MonadBuild m] [MonadLiftT BaseIO m] (b : FactBatch) : m Unit := do
  if b.imports.isEmpty && b.arts.isEmpty && b.cells.isEmpty && b.frozen.isEmpty &&
      b.taken + b.read + b.artsTaken + b.artsRead == 0 then
    return
  let ctx ← getBuildContext
  (ctx.usageFacts.atomically <| modify fun s => { s with
    imports := b.imports.foldl (fun m (k, v) => m.insert k (Dynamic.mk v)) s.imports
    arts := b.arts.foldl (fun m (k, v) => m.insert k (Dynamic.mk v)) s.arts
    cells := b.cells.foldl (fun m (k, v) => m.insert k (Dynamic.mk v)) s.cells
    frozen := b.frozen.foldl (fun m p => m.insert p ()) s.frozen
    taken := s.taken + b.taken, read := s.read + b.read
    artsTaken := s.artsTaken + b.artsTaken, artsRead := s.artsRead + b.artsRead
  } : BaseIO Unit)

/-- Whether the file has its recorded stamp now, comparing every field (`Lean.ModuleUsage.FileStamp`'s `BEq`).
A record's path stands for its pack while the pack has a stamp (`UsagePack.stampVia`). -/
def stampIs (file : ObservedFile) : BaseIO Bool := do
  match ← (UsagePack.stampVia file.path file.pack?).toBaseIO with
  | .ok (some s) => return s == file.stamp
  | _ => return false

/--
Whether each file of `files`, a record's files with the stamps it was read under, was seen with its stamp after `t0`,
the start of the decision that asks (`ContentHashes.t0`). Either a check of this build saw them all in one sweep and
then raised `observed` to a reading it took before that sweep, and that reading is later than `t0`
(`Lean.ModuleUsage.ObservedAt.after`: acquire order, strictly greater); or the caller sees them all now, after which
`observed` is raised to `t`, a reading the caller took before its first stat (`ObservedAt.raise`: release order, after
the whole sweep matched). A reading of another process or an earlier build is never in `observed`, which only this
build's checks make and raise.
-/
public def observedSince (observed : ModuleUsage.ObservedAt) (files : Array ObservedFile)
    (t0 t : UInt64) : BaseIO Bool := do
  if ← observed.after t0 then return true
  for file in files do
    unless ← stampIs file do return false
  observed.raise t
  return true

/--
Takes the artifact hashes of each `module` file of the closure (`importArts`) that the decision has not hashed from the
build's earlier reads (`ArtsFact`): one read of the same paths each of whose files was seen with the recorded stamp
after the decision started (`observedSince`). The decision then holds those hashes (`ContentHashes.arts`,
`ContentHashes.taken`) for every later `contentHash` of them. A module of which the decision hashed a file already keeps
the hashes it read, and a module `skip` names is taken elsewhere. Returns how many modules it took.
-/
def bindArts (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (skip : Name → Bool := fun _ => false) :
    JobM Nat := do
  let bound ← hashes.arts.get
  let snap ← usageFactsSnapshot
  let mut cands := #[]
  for (m, arts) in importArts do
    unless arts.isModuleSystem do continue
    if bound.contains m || skip m then continue
    let paths := arts.toArrays.flatten
    let some f := snap.artsFact? m paths.size | continue
    unless f.paths == paths do continue
    if ← paths.anyM fun p => return (← hashes.findStamped? p).isSome then continue
    cands := cands.push (m, f)
  if cands.isEmpty then return 0
  -- before the first stat of the pass
  let t ← ModuleUsage.monoNow
  let ok ← parallelMap cands fun (_, f) => observedSince f.observed f.files hashes.t0 t
  let mut taken := #[]
  let mut took := #[]
  for c in cands, b in ok do
    if b then
      took := took.push c
      for p in c.2.paths, d in c.2.digests do
        taken := taken.push (p, d)
  if took.isEmpty then return 0
  if ← logsUsageCutoffRecords then
    for (m, _) in took do logVerbose s!"usage cutoff: fact arts taken {m}"
  hashes.arts.modify fun all => took.foldl (fun a (m, f) => a.insert m f) all
  hashes.taken.modify fun all => taken.foldl (fun a (p, d) => a.insert p d) all
  return took.size

/--
A hash of every artifact of every `module` file in an import closure, with its name: the hash taken as a local
compile starts (`usekeyBefore`), which `Module.acceptUsekey` compares with the same hash as the compile ended, so that
a key is made only for a compile whose closure's `module` files did not change while it ran (`pinsHash` then describes
what the compile read). A module's
hashes come from the build's memo (`MemoArts`, `BuildContext.usageMemo`), for a module under the root package's
directory that this build hashed since this Lake last wrote its outputs; or from one earlier read of the build whose
files all have their stamps now (`bindArts`); or else from `contentHash` of each file. A read of the last kind, if each
of its stamps stood for its bytes, is published for later decisions (`publishFacts`), and the hashes of the last two
kinds are kept in the memo (`keepMemoArts`). The decision holds the hashes it took from the memo
(`ContentHashes.taken`), so that a key it writes names the bytes it checked.
-/
public def modsysHash (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) :
    JobM ModuleUsage.Digest := do
  let start ← stepClock
  -- the planted defect of the memo's test reads kept copies of some modules (`usageMemoPlant`)
  let importArts ← plantedArts importArts
  -- the memo as it is before this pass reads anything: hashes are kept only if no write came after this
  let memo ← if usageMemoOn then usageMemoSnapshot else pure {}
  let mut fromMemo : Std.HashMap Name MemoArts := {}
  unless memo.arts.isEmpty do
    let bound ← hashes.arts.get
    for (m, arts) in importArts do
      unless arts.isModuleSystem do continue
      if bound.contains m then continue
      let some a := (memo.arts.find? m).bind (·.get? MemoArts) | continue
      unless a.paths == arts.toArrays.flatten do continue
      -- a decision that holds another hash of a file of the module (it hashed the file itself) hashes it again
      if ← (a.paths.zip a.digests).anyM fun (p, d) => return (← hashes.find? p).any (· != d) then continue
      fromMemo := fromMemo.insert m a
    unless fromMemo.isEmpty do
      hashes.taken.modify fun all => fromMemo.fold (init := all) fun t _ a => Id.run do
        let mut t := t
        for p in a.paths, d in a.digests do
          t := t.insert p d
        return t
  let artsTaken ← bindArts hashes importArts (skip := fromMemo.contains)
  let bound ← hashes.arts.get
  let mut e : ModuleUsage.Enc := {}
  let mut read := #[]
  let mut toKeep : Array (Name × MemoArts) := #[]
  for (m, arts) in importArts do
    if arts.isModuleSystem then
      let paths := arts.toArrays.flatten
      e := e.name m |>.nat paths.size
      if let some a := fromMemo[m]? then
        for d in a.digests do
          e := e.digest d
      else if let some f := bound[m]? then
        for d in f.digests do
          e := e.digest d
        if usageMemoOn then toKeep := toKeep.push (m, {paths, digests := f.digests})
      else
        -- a module this decision hashed already gives the same hashes again, and was published then
        let fresh := (← paths.anyM fun p => return (← hashes.findStamped? p).isSome) == false
        let mut stamps := #[]
        let mut digests := #[]
        for path in paths do
          let (d, s?) ← contentHashStamped hashes path
          e := e.digest d
          digests := digests.push d
          stamps := stamps.push s?
        if fresh then read := read.push (m, paths, stamps, digests)
        if usageMemoOn then toKeep := toKeep.push (m, {paths, digests})
  let mut arts := #[]
  for (m, paths, stamps, digests) in read do
    let some stamps := stamps.mapM id | continue
    arts := arts.push ((m, paths.size), ({ paths, stamps, digests, observed := ← ModuleUsage.ObservedAt.new } : ArtsFact))
  publishFacts { artsTaken, artsRead := read.size, arts }
  unless toKeep.isEmpty do keepMemoArts memo toKeep
  if stepTimesOn then
    let mut modsysCount := 0
    for (_, a) in importArts do
      if a.isModuleSystem then modsysCount := modsysCount + 1
    noteStepCounts "modsysHash" start [importArts.size, modsysCount, artsTaken, read.size, fromMemo.size]
  return e.finish

/--
The modules of a closure (`importArts`) whose bytes a skip requires unchanged, from the compile's `.usage`: each
`module` file it loaded without data, for its IR only (a `closureFlat` row without `hasData`), with every part (`true`); and each
other `module` file whose IR the compile loaded (`FlatRow.hasIR`), with its `.ir.sig` and `.ir` alone (`false`): the
interpreter runs that code, and the runtime initializers it lists run, whatever the `.olean` digests say. A
non-`module` file's IR is in its `.olean`, which its binding covers. The rows list every workspace module the compile
loaded, so a `module` file without a row was not loaded at all (it is reached only through private imports) and is
not pinned: the rows' header digests keep it unloaded (design R5.4).
-/
def FlatRow.pins (rows : Array FlatRow) (importArts : NameMap ImportArtifacts) : Array (Name × Bool) := Id.run do
  if rows.isEmpty then
    -- no `module` file had digests: each one of the closure is pinned whole
    return importArts.foldl (init := #[]) fun ps m arts => if arts.isModuleSystem then ps.push (m, true) else ps
  let byName : NameMap FlatRow := rows.foldl (init := {}) fun rs r => rs.insert r.module r
  let mut pins := #[]
  for (m, arts) in importArts do
    unless arts.isModuleSystem do continue
    if let some r := byName.find? m then
      if !r.hasData then pins := pins.push (m, true)
      else if r.hasIR then pins := pins.push (m, false)
  return pins

@[inherit_doc FlatRow.pins]
def UsageSidecar.pins (usage : UsageSidecar) (importArts : NameMap ImportArtifacts) : Array (Name × Bool) :=
  FlatRow.pins usage.closureFlat importArts

/-- A hash of the pinned artifacts (`UsageSidecar.pins`) of the closure `importArts`, with their names: every part of a
module pinned whole, the IR parts of one pinned for its IR. A pinned module no longer in the closure hashes as such. -/
public def pinsHash (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (pins : Array (Name × Bool)) :
    JobM ModuleUsage.Digest := do
  let mut e := ({} : ModuleUsage.Enc).nat pins.size
  for (m, whole) in pins do
    e := e.name m |>.bool whole
    match importArts.find? m with
    | none => e := e.u8 0
    | some arts =>
      let parts := arts.toArrays
      let paths := if whole then parts.flatten else parts[1]?.getD #[]
      e := e.u8 1 |>.nat paths.size
      for p in paths do
        e := e.digest (← contentHash hashes p)
  return e.finish

/-- The view of `key`, the `.usekey` of the importee whose artifacts are `arts` and `.olean` is `olean`, for the level the
importer loads it at (`ImportView.of`), with the files of the importee's outputs the key binds that view to and their
hashes the key records (`KeyBinding`); `none` if the key has no view for that level. -/
def keyView (arts : ImportArtifacts) (olean records : FilePath) (key : UsekeySidecar) :
    Option (KeyBinding × BoundView) :=
  let bound (head : ImportHead) (exported : Bool) : BoundView := {head, exported, views := key.views, records}
  match ImportView.of arts with
  | .plain => some (#[(olean, key.olean)], bound key.importer false)
  | .exported => key.importerE?.map fun h => (#[(olean, key.olean)], bound h true)
  | .private => do
    let (server, priv) ← key.parts?
    return (#[(olean, key.olean), (← arts.oleanServer?, server), (← arts.oleanPrivate?, priv)],
      bound key.importer false)

/--
The `.olean` beside which importee `m`'s records lie (its `.usekey`, its `.usebind`, or the pack that holds them): for a
workspace module, the `.olean` of its own build directory (`Module.oleanFile`), where its build wrote them, also when
the `.olean` Lake hands an importer is another file of the same bytes (with the artifact cache on and nothing restored
into the build directory, the cache's copy); for any other module, `olean`, the handed `.olean`. The records stay bound
to the handed bytes: a key is taken only if the `.olean` hash it records is the handed file's (`readImportUsage?`).
-/
def importRecordsOlean (m : Name) (olean : FilePath) : JobM FilePath := do
  -- the planted defect of the memo's test hands a kept copy (`plantedArts`), whose records are copied beside it
  if let some dir := usageMemoPlant then
    if olean.parent == some (dir / m.toString) then return olean
  return match ← findModule? m with
    | some mod => mod.oleanFile
    | none => olean

/--
Reads the `.usekey` of the importee whose artifacts are `arts` as `importUsage?` does, without hashing its outputs:
the view of the key for the level the importer loads it at (`ImportView.of`), with the files of the importee's outputs
the key binds that view to and their hashes the key records (`KeyBinding`). The records lie beside `records`
(`importRecordsOlean`); the binding is to `olean`, the handed `.olean`. `none` if there is no key of this format
version, or it has no view for that level. With the stamp of the sidecar the value stands for
(`readUsageSidecarStamped`).
-/
def readImportSidecarsStamped? (arts : ImportArtifacts) (olean : FilePath) (records := olean) :
    JobM (Option (KeyBinding × BoundView) × Option ModuleUsage.FileStamp) := do
  let (key?, stamp?) ← readUsageSidecarStamped UsekeySidecar usekeyVersion (records.withExtension "usekey")
  if let some key := key? then return (keyView arts olean records key, stamp?)
  -- An importee whose compile had no key binds its `.usage` to its outputs for its importers in a record of its own
  -- (`Module.usebindFile`), which its own keep never reads
  let (bind?, bindStamp?) ← readUsageSidecarStamped UsekeySidecar usekeyVersion (records.withExtension "usebind")
  let some bind := bind? | return (none, stamp?)
  return (keyView arts olean records bind, bindStamp?)

@[inherit_doc readImportSidecarsStamped?]
def readImportSidecars? (arts : ImportArtifacts) (olean : FilePath) (records := olean) :
    JobM (Option (KeyBinding × BoundView)) :=
  return (← readImportSidecarsStamped? arts olean records).1

/--
What a build first read of an imported module's sidecars at one level (`readImportSidecars?`), with the `.olean` hash
its key records, kept in `BuildContext.usageViews` under `UsageView.key`. Every importer-side read fills it, if it is
empty: `importUsage?`, in any module's check or `Module.acceptUsekey`, and the usage index's pre-filter
(`usagePrefilter`). A module's reads of its own sidecars do not. In a build no other process writes to, an importee's
view is what every check of the build reads of it, since a module is checked after its whole closure is done, and
built at most once per build.
-/
structure UsageView where
  read? : Option (Option ModuleUsage.Digest × BoundView)
  deriving TypeName

/-- The path `BuildContext.usageViews` keeps the view at `view` of the importee whose `.olean` is `olean` under: its
`.usage`, or for the private view of a `module` file a path beside it that no file has. -/
def UsageView.key (olean : FilePath) (view : ImportView) : FilePath :=
  olean.withExtension (if view == .private then "usage.private" else "usage")

/-- A read's view (`UsageView.read?`): its `UsageImport` with the `.olean` hash its binding names. -/
def UsageView.ofRead (olean : FilePath) (read? : Option (KeyBinding × BoundView)) :
    Option (Option ModuleUsage.Digest × BoundView) :=
  read?.map fun (binds, imp) => ((binds.find? (·.1 == olean)).map (·.2), imp)

/--
The build's view under `viewFile` (`UsageView`), made `read?` if it has none: returns it, and whether it was made now.
A view is never replaced.
-/
def freezeUsageView (viewFile : FilePath) (read? : Option (Option ModuleUsage.Digest × BoundView)) :
    JobM (Option (Option ModuleUsage.Digest × BoundView) × Bool) := do
  ((← getBuildContext).usageViews.get (hash viewFile)).atomically do
    if let some view := (← getThe (Lean.PHashMap FilePath Dynamic)).find? viewFile then
      let some view := view.get? UsageView | error s!"{viewFile}: cached usage view has the wrong type"
      return (view.read?, false)
    modifyThe (Lean.PHashMap FilePath Dynamic) (·.insert viewFile (Dynamic.mk (UsageView.mk read?)))
    return (read?, true)

/--
The build's view of importee `m` (`UsageView`) at the level `importArts` gives it, read now if the build has none, and
whether it was read now. `none` if `m` has no `.olean` in `importArts`.
-/
public def usageView? (importArts : NameMap ImportArtifacts) (m : Name) :
    JobM (Option (Option ModuleUsage.Digest × BoundView) × Bool) := do
  let some arts := importArts.find? m | return (none, false)
  let some olean := arts.olean? | return (none, false)
  let viewFile := UsageView.key olean (ImportView.of arts)
  let frozen? ← ((← getBuildContext).usageViews.get (hash viewFile)).atomically do
    return (← getThe (Lean.PHashMap FilePath Dynamic)).find? viewFile
  if let some view := frozen? then
    let some view := view.get? UsageView | error s!"{viewFile}: cached usage view has the wrong type"
    return (view.read?, false)
  let records ← importRecordsOlean m olean
  freezeUsageView viewFile (UsageView.ofRead olean (← readImportSidecars? arts olean records))

/-- The `.olean` of importee `m` in `importArts` and what a read of its sidecars found (`readImportSidecars?`), or
`none` if `importArts` has no `.olean` for it: what the binding of `m` takes (`readImportUsage?`). With the stamp of
the sidecar the read stands for. -/
def readImportSidecarsOf? (importArts : NameMap ImportArtifacts) (m : Name) :
    JobM (Option (FilePath × Option (KeyBinding × BoundView)) × Option ModuleUsage.FileStamp) := do
  let some arts := importArts.find? m | return (none, none)
  let some olean := arts.olean? | return (none, none)
  let (read?, stamp?) ← readImportSidecarsStamped? arts olean (← importRecordsOlean m olean)
  return (some (olean, read?), stamp?)

/--
The `.olean` of an importee and what its importers read of its `.usage` (`UsageImport`) at the level the importer
loads it at, from `read`, the decision's read of its sidecars (`readImportSidecarsOf?`, whose log this replays), or
`none` if nothing shows that those fields describe the importee's outputs. They come from its `.usekey` alone (the
view `UsekeySidecar.importer` or `importerE?` holds, copied from the `.usage` the key was written from), and only if
the key records the current bytes of each output that view describes (`KeyBinding`, `contentHash`): the `.olean`, and
for the private view of a `module` file its `.olean.server` and `.olean.private` too. The key is one file, read once
per decision, so the check sees one state of the module or none even while another workspace rebuilds it. An output
rewritten behind Lake's back (e.g., by `lean -o` of other contents, which leaves the old sidecars and `.hash`) is not
checked against the old key either, and a `.usage` beside the key is never read: one from another compile changes
nothing. The build's view of the importee (`UsageView`) is what this binding takes, if the build had none.

With each file of the binding the read hashed, with its stamp and hash, or `none` if the stamp of one did not stand for
its bytes.
-/
def readImportUsage? (hashes : ContentHashes) (read : SidecarRead) (view : ImportView) :
    JobM (Option (FilePath × BoundView) ×
      Option (Array (FilePath × ModuleUsage.FileStamp × ModuleUsage.Digest))) := do
  let some (olean, read?) ← replayRun read | return (none, some #[])
  discard <| freezeUsageView (UsageView.key olean view) (UsageView.ofRead olean read?)
  let some (binds, imp) := read? | return (none, some #[])
  let mut hashed := #[]
  let mut stood := true
  for (file, recorded) in binds do
    let (hash, stamp?) ← contentHashStamped hashes file
    match stamp? with
    | some s => hashed := hashed.push (file, s, hash)
    | none => stood := false
    unless recorded == hash do return (none, if stood then some hashed else none)
  return (some (olean, imp), if stood then some hashed else none)

/-- The binding that `readImportUsage?` computes from the read `read?` of the importee whose `.olean` is `olean`, with
the files `hashed` that read hashed, each with its stamp and hash, or `none` if the binding needs a hash `hashed` does
not hold. -/
def ImportFact.bindingOf (olean : FilePath) (read? : Option (KeyBinding × BoundView))
    (hashed : Array (FilePath × ModuleUsage.FileStamp × ModuleUsage.Digest)) :
    Option (Option (FilePath × BoundView)) :=
  match read? with
  | none => some none
  | some (binds, imp) => Id.run do
    for (file, recorded) in binds do
      let some (_, _, d) := hashed.find? (·.1 == file) | return none
      unless d == recorded do return some none
    return some (some (olean, imp))

/-- A new record (`ImportFact`) of the read `read?` at `view` of the importee whose `.olean` is `olean` from the bytes
of `sidecar` under `stamp`, with what every decision that takes it derives from those (`ImportFact.bindingOf`, the
files with their stamps and their packs, the `.usage` path), and an observation reading of 0 (`observedSince`). -/
public def ImportFact.make (olean : FilePath) (view : ImportView) (sidecar : FilePath) (stamp : ModuleUsage.FileStamp)
    (read? : Option (KeyBinding × BoundView))
    (hashed : Array (FilePath × ModuleUsage.FileStamp × ModuleUsage.Digest)) : BaseIO ImportFact :=
  return {
    olean, view, sidecar, stamp, read?, hashed
    observed := ← ModuleUsage.ObservedAt.new
    files := #[.ofPath sidecar stamp] ++ hashed.map fun (f, s, _) => .ofPath f s
    binding := ImportFact.bindingOf olean read? hashed
    usageFile := UsageView.key olean view
  }

/--
Takes from the build's earlier reads (`BuildContext.usageFacts`) the record (`ImportFact`) of each module of `mods`,
which the decision has not read: one of the importee's `.olean` and view (`ImportView.of`) in `importArts`, each of
whose files was seen with the recorded stamp after the decision started (`observedSince`: in a stat of this pass, or
of another check of the build that came after the decision's start), and none of whose hashed files the decision has
hashed. A taken record serves the binding of its module in the decision (`ContentHashes.facts`), and its hashes every
`contentHash` of those files (`ContentHashes.taken`). The stamps are read in parallel (`parallelMap`). Returns the
snapshot it looked in and how many records it took.
-/
def bindFacts (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (mods : Array Name) :
    JobM (UsageFacts × Nat) := do
  let snap ← usageFactsSnapshot
  let mut cands := #[]
  for m in mods do
    let some arts := importArts.find? m | continue
    let some olean := arts.olean? | continue
    let view := ImportView.of arts
    let some f := snap.importFact? (ImportFact.key m view) | continue
    unless f.olean == olean && f.view == view do continue
    if ← f.hashed.anyM fun (p, _, _) => return (← hashes.findStamped? p).isSome then continue
    cands := cands.push (m, f)
  if cands.isEmpty then return (snap, 0)
  -- before the first stat of the pass
  let t ← ModuleUsage.monoNow
  let ok ← parallelMap cands fun (_, f) => observedSince f.observed f.files hashes.t0 t
  let mut took := #[]
  let mut taken := #[]
  for c in cands, b in ok do
    if b then
      took := took.push c
      for (p, _, d) in c.2.hashed do taken := taken.push (p, d)
  unless took.isEmpty do
    if ← logsUsageCutoffRecords then
      for (m, _) in took do logVerbose s!"usage cutoff: fact import taken {m}"
    hashes.facts.modify fun all => took.foldl (fun a (m, f) => a.insert m f) all
    hashes.taken.modify fun all => taken.foldl (fun a (p, d) => a.insert p d) all
  return (snap, took.size)

/--
Binds (`readImportUsage?`) each module of `mods` that the decision has not bound so yet (`ContentHashes.imports`), each
with its log and error, which the step that binds the module replays (`importUsage?`). A module inside the root
package's directory that this build read already at the same level, since this Lake last wrote its outputs or records,
is bound as that read bound it (`BuildContext.usageMemo`), with no log, and the hashes of the files that binding hashed
are the ones that read took (`ContentHashes.taken`), so that a key or index entry the decision writes names exactly the
bindings it checked. Any other module is bound from one of two sources: the build's earlier read of it whose files all
have their stamps now (`bindFacts`), whose binding is what `readImportUsage?` computes from the same bytes, with no
log; or a read of its sidecars once per decision (`readImportSidecarsOf?`, `ContentHashes.sidecarReads`), many in
parallel (`parallelRuns`). A read of the second kind that logged nothing, threw nothing and stood for its bytes is
published for later decisions (`ImportFact`, `publishFacts`). A binding of either kind that logged nothing and threw
nothing, of a module inside the workspace, is kept in the memo (`keepMemoBinding`). A binding freezes the importee's
view (`freezeUsageView`) as `readImportUsage?` does, unless the build's snapshot shows the view exists.
-/
def readImports (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (mods : Array Name) : JobM Unit := do
  let start ← stepClock
  let reads := hashes.imports
  let known ← reads.get
  let mods := mods.filter (!known.contains ·)
  if mods.isEmpty then return
  -- the planted defect of the memo's test reads kept copies of some modules (`usageMemoPlant`)
  let importArts ← plantedArts importArts mods
  let viewOf (m : Name) : ImportView := (importArts.find? m).elim .plain ImportView.of
  let pathsOf (m : Name) : Array FilePath := (importArts.find? m).elim #[] (·.toArrays.flatten)
  -- the memo as it is before this pass reads anything: a read is kept only if no write came after this
  let memo ← if usageMemoOn then usageMemoSnapshot else pure {}
  let mut memoed : Array (Name × MemoBinding) := #[]
  let mut unmemoed : Array Name := #[]
  for m in mods do
    if let some b := (memo.bindings.find? (ImportFact.key m (viewOf m))).bind (·.get? MemoBinding) then
      if (importArts.find? m).any fun a => a.olean? == some b.olean && ImportView.of a == b.view &&
          a.toArrays.flatten == b.paths then
        -- a decision that holds another hash of a file of the binding (it hashed the file itself) reads it again
        unless ← b.hashed.anyM fun (p, d) => return (← hashes.find? p).any (· != d) do
          memoed := memoed.push (m, b)
          continue
    unmemoed := unmemoed.push m
  unless memoed.isEmpty do
    reads.modify fun all => memoed.foldl (fun a (m, b) => a.insert m (#[], .ok b.binding)) all
    hashes.taken.modify fun all => memoed.foldl (init := all) fun a (_, b) =>
      b.hashed.foldl (fun a (p, d) => a.insert p d) a
    if ← logsUsageCutoffRecords then
      for (m, _) in memoed do logVerbose s!"usage cutoff: memo taken {m}"
  let mods := unmemoed
  if mods.isEmpty then
    if stepTimesOn then noteStepCounts "readImports" start [memoed.size, 0, 0, 0, 0]
    return
  let sidecars ← hashes.sidecarReads.get
  let had ← hashes.facts.get
  let (snap, taken) ← bindFacts hashes importArts (mods.filter fun m => !had.contains m && !sidecars.contains m)
  let facts ← hashes.facts.get
  let mut fast : Array (Name × ImportRead) := #[]
  let mut slow : Array Name := #[]
  let mut frozen : Array FilePath := #[]
  for m in mods do
    let some (f, b) := facts[m]?.bind fun f => (f, ·) <$> f.binding
      | slow := slow.push m
    let usageFile := f.usageFile
    if snap.frozen.contains usageFile then
      fast := fast.push (m, (#[], .ok b))
      continue
    let r ← loggedRun do
      discard <| freezeUsageView usageFile (UsageView.ofRead f.olean f.read?)
      return b
    if r.1.isEmpty && r.2 matches .ok _ then frozen := frozen.push usageFile
    fast := fast.push (m, r)
  unless fast.isEmpty do
    reads.modify fun all => fast.foldl (fun a (m, r) => a.insert m r) all
  if usageMemoOn then
    for (m, r) in fast do
      let (#[], .ok b) := r | continue
      let some f := facts[m]? | continue
      keepMemoBinding memo m
        {olean := f.olean, view := f.view, paths := pathsOf m, hashed := f.hashed.map fun (p, _, d) => (p, d),
         binding := b}
  if slow.isEmpty then
    publishFacts { frozen, taken }
    if stepTimesOn then noteStepCounts "readImports" start [memoed.size + mods.size, taken, fast.size, 0, 0]
    return
  let runs ← parallelRuns slow fun m => do
    let (read, stamp?, fresh) ← match sidecars[m]? with
      | some (read, stamp?) => pure (read, stamp?, false)
      | none => match facts[m]? with
        | some f => pure (((#[], .ok (some (f.olean, f.read?))) : SidecarRead), some f.stamp, false)
        | none => do
          let r ← loggedRun (readImportSidecarsOf? importArts m)
          pure ((r.1, r.2.map (·.1)), r.2.toOption.bind (·.2), true)
    let (b, hashed?) ← readImportUsage? hashes read (viewOf m)
    return (if fresh then some (read, stamp?) else none, b, hashed?, read, stamp?)
  reads.modify fun reads => Id.run do
    let mut reads := reads
    for m in slow, r in runs do
      reads := reads.insert m (r.1, r.2.map (·.2.1))
    return reads
  hashes.sidecarReads.modify fun all => Id.run do
    let mut all := all
    for m in slow, r in runs do
      if let .ok (some read, _) := r.2 then all := all.insert m read
    return all
  let mut imports : Array (Name × ImportFact) := #[]
  let mut read := 0
  for m in slow, r in runs do
    if r.2 matches .ok (some _, _) then read := read + 1
    unless r.1.isEmpty do continue
    let .ok (_, b, hashed?, (#[], .ok (some (olean, read?))), stamp?) := r.2 | continue
    let view := viewOf m
    if usageMemoOn then
      -- the hashes the binding compared: those its read stamped, or else those the decision holds, such as a
      -- `module` file's artifact hashes that `modsysHash` took from the memo (`ContentHashes.taken`, no stamp)
      let files : Array (FilePath × ModuleUsage.Digest) ← match hashed? with
        | some hashed => pure (hashed.map fun (p, _, d) => (p, d))
        | none => (read?.elim #[] (·.1)).filterMapM fun (p, _) => return (← hashes.find? p).map (p, ·)
      keepMemoBinding memo m {olean, view, paths := pathsOf m, hashed := files, binding := b}
    let some hashed := hashed? | continue
    let some stamp := stamp? | continue
    imports := imports.push
      (ImportFact.key m view,
        ← ImportFact.make olean view ((← importRecordsOlean m olean).withExtension "usekey") stamp read? hashed)
  publishFacts { imports, frozen, taken, read }
  if stepTimesOn then
    noteStepCounts "readImports" start [memoed.size + mods.size, taken, fast.size, slow.size, read]

/--
`readImportUsage?` of `m`, read once per decision (`readImports`, `ContentHashes.imports`). Logs what that read logged
the first time the decision binds `m`, and throws its error each time.
-/
def importUsage? (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (m : Name) :
    JobM (Option (FilePath × BoundView)) := do
  let reads := hashes.imports
  unless (← reads.get).contains m do readImports hashes importArts #[m]
  let some r := (← reads.get)[m]? | return none
  if !r.1.isEmpty && (r.2 matches .ok _) then
    reads.modify (·.insert m (#[], r.2))
  replayRun r

/--
The whole view (`UsageImport`) of the bound importee `b` (`.usekey` version 28, `doc/dev/usekey.md`): from its views
record beside `b.records` (`.usekeyviews`, held in the importee's pack or fetched by the build service's digest the pack
names, `readSidecarBytes?`), taken only if the record has the key's digest and sizes (`ViewsRef`), the view at `b`'s
level parses, and it has the head the key holds (`ImportHead.describes`). The parse is kept per build under the record's
digest and the level (`BuildContext.usageViews`), so that a build reads an importee's views once; the head is compared
on every call, since another key could name the same record. An error names why the binding has no view.
-/
def BoundView.full? (b : BoundView) : JobM (Except String UsageImport) := do
  let level := if b.exported then "exported" else "private"
  let key := FilePath.mk s!"usekeyviews:{b.views.digest.hex}:{level}"
  let shard := (← getBuildContext).usageViews.get (hash key)
  let path := b.records.withExtension "usekeyviews"
  let cached? ← shard.atomically (return (← getThe (Lean.PHashMap FilePath Dynamic)).find? key)
  let v ← match cached?.bind (·.get? UsageImport) with
    | some v => pure v
    | none => do
      let some (bytes, _, _) ← readSidecarBytes? path (some b.views.digest)
        | return .error s!"{path}: no views record with the digest its key names"
      unless bytes.size == b.views.importer + b.views.importerE?.getD 0 do
        return .error s!"{path}: its size is not the one its key gives"
      let (start, size) ← if b.exported then
          match b.views.importerE? with
          | some n => pure (b.views.importer, n)
          | none => return .error s!"{path}: its key names no exported view"
        else pure (0, b.views.importer)
      let some text := String.fromUTF8? (bytes.extract start (start + size))
        | return .error s!"{path}: a view is not UTF-8"
      let v ← match Json.parse text >>= UsageImport.ofJson? with
        | .ok v => pure v
        | .error e => return .error s!"{path}: a view does not parse: {e}"
      shard.atomically (modifyThe (Lean.PHashMap FilePath Dynamic) (·.insert key (Dynamic.mk v)))
      pure v
  unless b.head.describes v (withClosures := !b.exported) do
    return .error s!"{path}: a view does not have the head its key records"
  return .ok v

/-- The `.olean` of importee `m` and its whole view (`BoundView.full?`) at the level `importArts` gives it, bound to its
current outputs (`importUsage?`): what a decision reads of an importee beyond the head. `none` if `importUsage?`
accepts nothing for `m`, or, with a line in the log that names the reason, if the binding has no view. Read once per
decision (`ContentHashes.wholeViews`). -/
def importView? (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (m : Name) :
    JobM (Option (FilePath × UsageImport)) := do
  hashes.viewQueries.modify (· + 1)
  if let some r := (← hashes.wholeViews.get)[m]? then return r
  hashes.viewNames.modify (·.insert m)
  let r ← do
    let some (olean, b) ← importUsage? hashes importArts m | pure none
    hashes.viewReads.modify (· + 1)
    match ← b.full? with
    | .ok v => pure (some (olean, v))
    | .error why =>
      logVerbose s!"usage cutoff: {m}: no view: {why}"
      pure none
  hashes.wholeViews.modify (·.insert m r)
  return r

unsafe def sameClosureUnsafe (a b : NameMap ImportArtifacts) : Bool := ptrEq a b

/-- Whether `a` and `b` are one map object: a decision's view describes the closure it was made from, and is made again
for any other. Opaque: compiled code compares the pointers (`sameClosureUnsafe`), and nothing may be proved of it. -/
@[implemented_by sameClosureUnsafe] opaque sameClosure (a b : NameMap ImportArtifacts) : Bool

/-- The decision's view of its closure `importArts` (`ClosureView`): made from `importArts` and the build's cells
(`UsageFacts.cell?`, else `findModule?`) the first time a check of the decision asks, then kept
(`ContentHashes.view`). -/
def ContentHashes.closureView (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) : JobM ClosureView := do
  if let some c ← hashes.view.get then
    if sameClosure c.importArts importArts then return c.view
  let snap ← usageFactsSnapshot
  let mut entries := Array.emptyWithCapacity importArts.size
  let mut keyed := Array.emptyWithCapacity importArts.size
  for (m, arts) in importArts do
    let cell? := snap.cell? m
    let findable ← match cell? with
      | some c => pure c.findable
      | none => do pure (← findModule? m).isSome
    entries := entries.push { name := m, arts, cell?, findable, index := keyed.size }
    keyed := keyed.push m
  let view := { entries, keyed }
  hashes.view.set (some { importArts, view })
  return view

/--
The view of `importArts` with the decision's binding of each of its keyed modules (`ClosureView.keyed`, in order,
`ContentHashes.imports`): after `readImports` of them all, the first time a check of the decision asks, then kept
(`ContentHashes.view`). It holds what a snapshot of `ContentHashes.imports` taken then holds; a check takes a binding
through `KeyedBindings.usage?` or `KeyedBindings.now`, which go to the decision's map for one with a log, as a snapshot
of its own would.
-/
def boundKeyed (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) : JobM (ClosureView × KeyedBindings) := do
  let view ← hashes.closureView importArts
  if let some c ← hashes.view.get then
    if let some b := c.bound? then return (view, b)
  readImports hashes importArts view.keyed
  let reads ← hashes.imports.get
  let b : KeyedBindings := { bound := view.keyed.map (reads[·]?) }
  -- the closure view just made or checked is this closure's: `closureView` keeps only the last one it made
  hashes.view.modify (·.map fun c => { c with bound? := some b })
  return (view, b)

/-- The binding of the view's entry `e` in `b`. -/
@[inline] def KeyedBindings.get? (b : KeyedBindings) (e : ClosureEntry) : Option ImportRead :=
  b.bound[e.index]?.join

/-- `importUsage?` of the view's entry `e`, from its binding in `b` when that binding logged nothing
and threw nothing: `importUsage?` then only returns it, and an entry with no log is never replaced. Otherwise
`importUsage?` itself, which replays the binding's log the first time a step of the decision meets it. -/
@[inline] def KeyedBindings.usage? (b : KeyedBindings) (hashes : ContentHashes) (importArts : NameMap ImportArtifacts)
    (e : ClosureEntry) : JobM (Option (FilePath × BoundView)) := do
  if let some (log, .ok r) := b.get? e then
    if log.isEmpty then return r
  importUsage? hashes importArts e.name

/-- The binding of the view's entry `e` that a snapshot of `ContentHashes.imports` taken now holds (none:
`(#[], .ok none)`): its binding in `b`, unless that holds a log, which a step may have replayed and dropped since
(`importUsage?`). -/
def KeyedBindings.now (b : KeyedBindings) (hashes : ContentHashes) (e : ClosureEntry) : BaseIO ImportRead := do
  if let some r := b.get? e then
    if r.1.isEmpty then return r
  return (← hashes.imports.get)[e.name]?.getD (#[], .ok none)

/--
`Lean.ModuleUsage.specProviders` of the specialization-cache keys a module looked up (`lookups`, the first components
of `UsageSidecar.specLookups`) over the keys (`UsageImport.specKeys`) of its closure's workspace modules, which
`specKeys? m` gives, or `none` if it gives none for one.
-/
def specProvidersIn (lookups : Array ModuleUsage.Digest) (importArts : NameMap ImportArtifacts)
    (specKeys? : Name → JobM (Option (Array (ModuleUsage.Digest × Name)))) :
    JobM (Option (Array (ModuleUsage.Digest × ModuleUsage.Digest))) := do
  let mut modules : Array (Name × Array (ModuleUsage.Digest × Name)) := #[]
  for (m, _) in importArts do
    let some keys ← specKeys? m | return none
    modules := modules.push (m, keys)
  return some (ModuleUsage.specProviders lookups modules)

/-- The workspace modules a compile loaded with data, from its `closureFlat` rows, for a closure checked row by row
(`flatClosure`; `none` for a record without rows): a workspace module of Lake's closure without a row was not loaded at all
(design R5.4), and one with a row without `hasData` was loaded for its IR only and is pinned whole
(`UsageSidecar.pins`). -/
def FlatRow.loadedWithData? (rows : Array FlatRow) : Option NameSet :=
  if rows.isEmpty then none else
  some <| rows.foldl (init := {}) fun s r => if r.hasData then s.insert r.module else s

@[inherit_doc FlatRow.loadedWithData?]
def UsageSidecar.loadedWithData? (usage : UsageSidecar) : Option NameSet := FlatRow.loadedWithData? usage.closureFlat

/-- The direct workspace imports of the module, sorted by `Name.quickLt`, each once. -/
def directModules (presetup : ModulePreSetup) : Array Name :=
  presetup.directImports.filterMap (·.module?) |>.map (·.name) |>.qsort Name.quickLt |>.eraseReps

/--
The digest `closureHash` folds from the recorded `closure` digest of each direct workspace import, which
`closure? m` gives, with its name, or `none` if it gives none for one.
-/
def foldClosureHash (presetup : ModulePreSetup) (closure? : Name → JobM (Option ModuleUsage.Digest)) :
    JobM (Option ModuleUsage.Digest) := do
  let mods := directModules presetup
  let mut e := ({} : ModuleUsage.Enc).nat mods.size
  for m in mods do
    let some closure ← closure? m | return none
    e := e.name m |>.digest closure
  return some e.finish

/--
A digest of the recorded `closure` digest of each direct workspace import, with its name, or `none`
if `importUsage?` accepts nothing for one, or, given `importedClosures?` (`UsageSidecar.importedClosures`), if one's
`closure` is not the one the compile imported. A module's closure is its direct imports plus their closures; a direct
toolchain import is pinned by the source text and the Lean githash (local trace). A module is replayed only if this
digest is unchanged and every edge of its closure is current (`UsageDecide.edgesCurrent`), so every workspace module's
recorded closure digest is its current closure, and this digest covers the importer's whole closure. Without
`importedClosures?` it is computed once per decision (`ContentHashes.closure`). The direct imports are read in
parallel (`readImports`).
-/
def closureHash (hashes : ContentHashes) (presetup : ModulePreSetup)
    (importArts : NameMap ImportArtifacts)
    (importedClosures? : Option (NameMap ModuleUsage.Digest) := none) :
    JobM (Option ModuleUsage.Digest) := do
  let memo? := if importedClosures?.isNone then some hashes.closure else none
  if let some memo := memo? then
    if let some closure ← memo.get then return closure
  readImports hashes importArts (directModules presetup)
  let closure ← foldClosureHash presetup fun m => do
    let some (_, imp) ← importUsage? hashes importArts m | return none
    if let some imported := importedClosures? then
      unless imported.find? m == some imp.closure do return none
    return some imp.closure
  if let some memo := memo? then memo.set (some closure)
  return closure

/--
A direct workspace import whose closure now is not the one the module's compile imported, as the module's key records
it (`UsekeySidecar.importer`, `UsageImport.importedClosures`), with its current closure (`none` if `importUsage?`
accepts nothing for it), looked for only among the imports whose `.usekey` changed after `usekeyFile`, the
module's own; `none` if each of those has the closure the compile imported. The key's `closure` folds the imported
closures (`Module.acceptUsekey`), so such an import shows that the closure `closureHash` folds now is not
the key's: the verdict that reads every direct import would compile too. A root module that imports every module of a
workspace finds it among the few imports a round rebuilt, where `closureHash` reads every direct import. The
imports' stamps are read in parallel (`parallelRuns`); an import whose `.usekey` cannot be stamped is read.
-/
def changedDirectImport? (hashes : ContentHashes) (presetup : ModulePreSetup) (importArts : NameMap ImportArtifacts)
    (key : UsekeySidecar) (usekeyFile : FilePath) : JobM (Option (Name × Option ModuleUsage.Digest)) := do
  let some own ← UsagePack.sidecarStamp usekeyFile | return none
  let mods := directModules presetup
  let runs ← parallelRuns mods fun m => do
    let some arts := importArts.find? m | return false
    let some olean := arts.olean? | return false
    let some s ← UsagePack.usekeyStamp ((← importRecordsOlean m olean).withExtension "usekey") | return true
    return s.mtimeSec > own.mtimeSec || (s.mtimeSec == own.mtimeSec && s.mtimeNsec > own.mtimeNsec)
  for m in mods, r in runs do
    unless (← replayRun r) do continue
    let current := (← importUsage? hashes importArts m).map (·.2.closure)
    let recorded := key.importedClosure? m
    if current.isNone || current != recorded then
      return some (m, current)
  return none

/-- Whether `m`, a module of a closure, is a workspace module (`findModule?`): its cell's answer in `snap`
(`ModuleCell.findable`), which a build computes once per module, or else `findModule?`. -/
def closureFindable (snap : UsageFacts) (m : Name) : JobM Bool := do
  if let some c := snap.cell? m then return c.findable
  return (← findModule? m).isSome

/--
The direct workspace imports of a non-`module` module, through which the build's memo (`BuildContext.usageMemo`) may
check its closure (`noUntrustedFromMemo`); `none` for a `module` file, whose closure loads its imports at the
levels its own flags give, which the memo's verdicts do not describe. A non-`module` module loads every module it
reaches at the private level, so its closure is the union of its direct imports' closures at that level.
-/
public def memoRoots? (presetup : ModulePreSetup) : Option (Array Module) :=
  if presetup.isModule then none else some (presetup.directImports.filterMap (·.module?))

/--
The binding of closure module `m` in the decision (`importUsage?`, reading it if the decision has not), with whether
the build's memo holds it at the level the decision reads (`BuildContext.usageMemo`), or `none` if that read logged
anything or threw: a check that takes a binding without walking the closure meets no log, so such a module is left to
the walk (`untrustedClosureModules`), which replays it.
-/
def quietBinding? (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (m : Name) :
    JobM (Option (Option (FilePath × BoundView) × Bool)) := do
  -- a module the walk would not meet is bound by none of its checks
  let some arts := importArts.find? m | return none
  readImports hashes importArts #[m]
  let some (log, r) := (← hashes.imports.get)[m]? | return none
  unless log.isEmpty do return none
  let .ok b := r | return none
  let view := ImportView.of arts
  let kept := ((← usageMemoSnapshot).bindings.find? (ImportFact.key m view)).bind (·.get? MemoBinding)
    |>.any fun k => some k.olean == arts.olean? && k.view == view
  return some (b, kept)

/--
The verdict on the closure of `root` (`ClosureVerdict`), a module of the decision's closure `importArts`, as the build's
memo has it for its current generation (`BuildContext.usageMemo`), or else made now: from the cells of the modules it
reaches (`ModuleCell`: their imports that are workspace modules, and whether each is findable), each verdict from those
of its imports, and the binding of each findable import inside the root package's directory (`memoInWorkspace?`),
from the memo or read now in the decision (`quietBinding?`), at the level the decision loads it. Only a decision of a
non-`module` module asks (`memoRoots?`): it loads every module at the level its kind gives, so a verdict holds for every
such decision. The modules outside that directory are listed, not bound: each check binds them itself. A verdict made
from bindings the memo holds, and from verdicts so made, is kept for the generation, so that each module's verdict is
made once per generation; one that took a binding the memo does not hold (a read that raced a write) holds for this
decision only. `none` if a module the closure reaches has no cell, or a binding logged or threw.
-/
def closureVerdict? (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (snap : UsageFacts)
    (root : Module) : JobM (Option ClosureVerdict) := do
  let memo ← usageMemoSnapshot
  let generation := memo.generation
  -- each verdict with whether it was made from what the memo holds
  let known (made : Std.HashMap Name (ClosureVerdict × Bool)) (m : Name) : Option (ClosureVerdict × Bool) := Id.run do
    if let some v := made[m]? then return some v
    let some v := (memo.verdicts.find? m).bind (·.get? ClosureVerdict) | return none
    return if v.generation == generation then some (v, true) else none
  let mut made : Std.HashMap Name (ClosureVerdict × Bool) := {}
  if let some (v, _) := known made root.name then return some v
  let some rootCell := snap.cell? root.name | return none
  -- a walk of the modules without a verdict, each after its imports
  let mut stack : Array (Module × Array Module × Nat) := #[(root, rootCell.children, 0)]
  let mut onStack : Std.HashSet Name := ({} : Std.HashSet Name).insert root.name
  while h : 0 < stack.size do
    let (mod, children, i) := stack[stack.size - 1]'(by omega)
    if h' : i < children.size then
      stack := stack.set! (stack.size - 1) (mod, children, i + 1)
      let child := children[i]
      if (known made child.name).isSome || onStack.contains child.name then continue
      let some cell := snap.cell? child.name | return none
      stack := stack.push (child, cell.children, 0)
      onStack := onStack.insert child.name
      continue
    stack := stack.pop
    onStack := onStack.erase mod.name
    let mut untrusted := false
    let mut backed := true
    let mut outside : Array Name := #[]
    for child in children do
      let some (v, vBacked) := known made child.name | return none
      untrusted := untrusted || v.untrusted
      backed := backed && vBacked
      outside := v.outside.foldl (fun o m => if o.contains m then o else o.push m) outside
      if ← memoInWorkspace? child.name then
        if untrusted then continue
        let some cell := snap.cell? child.name | return none
        unless cell.findable do continue
        let some (binding, kept) ← quietBinding? hashes importArts child.name | return none
        backed := backed && kept
        if binding.isNone then untrusted := true
      else if !outside.contains child.name then
        outside := outside.push child.name
    let v : ClosureVerdict := {generation, untrusted, outside}
    made := made.insert mod.name (v, backed)
    if backed then
      (← getBuildContext).usageMemo.atomically <| modify fun s =>
        if s.generation == generation then {s with verdicts := s.verdicts.insert mod.name (Dynamic.mk v)} else s
  return made[root.name]?.map (·.1)

/--
`untrustedClosureModules` from the build's memo (`BuildContext.usageMemo`), for a non-`module` module whose direct
workspace imports are `roots` (`memoRoots?`), so that its closure (`importArts`) is exactly the modules they reach:
`true` if no module of it is untrusted, from each root's binding and closure verdict (`closureVerdict?`), and the
binding in the decision of each module outside the workspace; `false` if they show an untrusted module, or cannot
tell, and the walk must list them.
-/
def noUntrustedFromMemo (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (roots : Array Module) :
    JobM Bool := do
  let snap ← usageFactsSnapshot
  let mut outside : Array Name := #[]
  for root in roots do
    let some cell := snap.cell? root.name | return false
    unless importArts.contains root.name do return false
    if ← memoInWorkspace? root.name then
      if cell.findable then
        let some (binding, _) ← quietBinding? hashes importArts root.name | return false
        if binding.isNone then return false
    else if !outside.contains root.name then
      outside := outside.push root.name
    let some v ← closureVerdict? hashes importArts snap root | return false
    if v.untrusted then return false
    outside := v.outside.foldl (fun o m => if o.contains m then o else o.push m) outside
  for m in outside do
    unless importArts.contains m && (← closureFindable snap m) do continue
    let some (binding, _) ← quietBinding? hashes importArts m | return false
    if binding.isNone then return false
  return true

/--
The workspace modules of the closure (`importArts`) whose `.usage` importers do not trust (`importUsage?`), in walk
order: those without a usage key that binds the view their importer reads to their current outputs. With `roots?`,
the direct workspace imports of a non-`module` module whose closure `importArts` is (`memoRoots?`), the build's memo
may show that there is none (`noUntrustedFromMemo`) without a walk of the closure. Otherwise, or if there is one, the
closure's modules are read in parallel and walked from the decision's view (`boundKeyed`).
-/
def untrustedClosureModules (hashes : ContentHashes) (importArts : NameMap ImportArtifacts)
    (roots? : Option (Array Module) := none) : JobM (Array Name) := do
  -- `LAKE_STEP_TIMES`: `untrusted`, with the closure's size, 1 if the memo answered and 1 if the closure was walked
  let start ← stepClock
  if usageMemoOn then
    if let some roots := roots? then
      if ← noUntrustedFromMemo hashes importArts roots then
        if stepTimesOn then noteStepCounts "untrusted" start [importArts.size, 1, 0]
        return #[]
  let (view, bound) ← boundKeyed hashes importArts
  let mut out := #[]
  for e in view.entries do
    unless e.findable do continue
    if (← bound.usage? hashes importArts e).isNone then out := out.push e.name
  if stepTimesOn then noteStepCounts "untrusted" start [importArts.size, 0, 1]
  return out

/-- The first module of `untrusted` (`untrustedClosureModules`) that the compile loaded with data, given the modules it
did (`loaded?`, `FlatRow.loadedWithData?`); any with `none`. -/
def untrustedReadIn? (loaded? : Option NameSet) (untrusted : Array Name) : Option Name :=
  match loaded? with
  | some loaded => untrusted.find? loaded.contains
  | none => untrusted[0]?

/-- The first module of `untrustedClosureModules` whose records the compile read: for a closure checked row by row
(`flat`, `flatClosure`) with rows (`rows`, the `.usage`'s `closureFlat`), one it loaded with data
(`FlatRow.loadedWithData?`); otherwise any. -/
def FlatRow.untrustedRead? (rows : Array FlatRow) (flat : Bool) (untrusted : Array Name) : Option Name :=
  untrustedReadIn? (if flat then FlatRow.loadedWithData? rows else none) untrusted

@[inherit_doc FlatRow.untrustedRead?]
def UsageSidecar.untrustedRead? (usage : UsageSidecar) (flat : Bool) (untrusted : Array Name) : Option Name :=
  FlatRow.untrustedRead? usage.closureFlat flat untrusted

/--
The closure state `Module.acceptUsekey` must find unchanged after a local compile: the `modsysHash` of the closure
(`modsysBefore`), and the workspace modules of the closure that are untrusted — without a key binding their `.usage`
to their `.olean` (`untrustedClosureModules`); `acceptUsekey` keeps of them those the compile read
(`FlatRow.untrustedRead?`). A compile reads these at its start; `acceptUsekey` makes a key only when they still
hold, because another workspace can change a shared dependency while the module compiles. With `decision?`, the
module's decision before the compile (`Module.skipOrBuild`), the `modsysHash` is taken from the files it read, which
were read earlier, so the comparison is stricter. The untrusted modules are read now: a dependency's key can change
between the decision and the compile. Counted in `BuildContext.usageCutoffInFlight` while it runs (`countedInFlight`).
`who`, the module whose compile it is, names the steps it times (`timedStep`). With `roots?` (`memoRoots?`), the
untrusted modules may come from the build's memo (`untrustedClosureModules`).
-/
public def usekeyBefore (importArts : NameMap ImportArtifacts) (decision? : Option ContentHashes := none)
    (who : Name := .anonymous) (roots? : Option (Array Module) := none) :
    JobM (ModuleUsage.Digest × Array Name) := countedInFlight do
  let hashes ← ContentHashes.new
  let modsys ← timedStep who "ub.modsys" <| modsysHash (decision?.getD hashes) importArts
  return (modsys, ← timedStep who "ub.untrusted" <| untrustedClosureModules hashes importArts roots?)

/-- `usekeyBefore` for a service action, which takes no `modsysHash`: the action's part of the key holds the one of its
input root, which cannot change while it runs and which the action's digest names. -/
public def untrustedBefore (importArts : NameMap ImportArtifacts) (who : Name := .anonymous)
    (roots? : Option (Array Module) := none) : JobM (Array Name) := countedInFlight do
  timedStep who "ub.untrusted" <| untrustedClosureModules (← ContentHashes.new) importArts roots?

/--
The first workspace module of the closure (`importArts`) that the compile loaded with data but that carried no digests
when Lean compiled the module (`UsageSidecar.digested`), or `none`. A `.usage` records only imported constants that
have digests: without this, a module compiled against an `.olean` without digests (built with the cutoff off, or
rewritten by `lean -o` without `--usage`, which leaves the old sidecars beside it) would be replayed without checking
what it uses from that module. A toolchain module is pinned by the Lean githash in the local trace instead. For a
closure checked row by row (`flat`, `flatClosure`) with rows, only the modules the compile loaded with data
(`UsageSidecar.loadedWithData?`) need digests: a `module` file's compile loads some modules for their IR only, which
are pinned whole, and does not load others of Lake's closure at all (design R5.2).
-/
def UsageSidecar.uncoveredModule? (usage : UsageSidecar) (importArts : NameMap ImportArtifacts) (flat : Bool := false) :
    Option Name := Id.run do
  -- both in `Name.quickLt` order: one walk of `digested`
  let ds := usage.digested
  let loaded? := if flat then usage.loadedWithData? else none
  let mut i := 0
  for (m, _) in importArts do
    if let some loaded := loaded? then
      unless loaded.contains m do continue
    while h : i < ds.size do
      if Name.quickLt ds[i].1 m then i := i + 1 else break
    unless ds[i]?.any (·.1 == m) do return some m
  return none

/-- `UsageSidecar.uncoveredModule?` found none. -/
def UsageSidecar.coversClosure (usage : UsageSidecar) (importArts : NameMap ImportArtifacts) (flat : Bool := false) :
    Bool :=
  (usage.uncoveredModule? importArts flat).isNone

/--
The first way, as a compile reason, in which the closure a module's compile loaded (`UsageSidecar.closureFlat`) is not
the one a compile now loads with the same compiler tables, for a closure checked row by row (`flatClosure`; `none` if
it is that one): there, the closure does not compose from the direct imports' recorded closures (a `module` file's own
record is of its own level, which is not what an importer loads under it, and a `module` importer's import flags vary),
so the recursive check (`closureHash`, `UsageDecide.edgesCurrent`) does not apply. Each workspace module the compile loaded with digests
must still be in the closure (`importArts`), at the level the compile loaded it (`ImportView.of`), with a binding
(`importUsage?`) whose header imports (`UsageImport.imports`) and compiler-table digest (`UsageImport.table`) are those
the compile recorded. With every header the same, the loader computes the same closure in the same order with the same
levels, IR loads and data loads; each table digest the compile recorded is the stored one when that record held under
its resolver (`Lean.ModuleUsage.importedTableDigest`), and its module's own check keeps that record current, since the
record's names are among the ones it used. A row without data (a module loaded for its IR only) is pinned whole
(`UsageSidecar.pins`), which covers its header. A record with no row at all describes nothing, and fails. A row's header
digest covers the module's kind (`Lean.ModuleUsage.importsDigest`), so a module that changed between a `module` file
and a plain one fails its row.

With `moduleFilesOnly`, for a composed closure (not `flatClosure`): only the rows of the closure's current `module`
files, and no rows is no failure. Such a closure is composed from its direct imports' recorded closures, which another
workspace's rebuild of a `module` file below a row-checked plain intermediate can leave stale after that intermediate
was checked: the intermediate records no closure edge to a `module` file (`importClosures` leaves them out), so
`UsageDecide.edgesCurrent` cannot see it, and the importer's own rows of the `module` files are what still pin their headers
and tables. Plain rows stay with the composed check, which covers the load order of plain files (design R5.7). The
check binds the modules of the rows it compares, together (`readImports`), not the whole closure.
-/
def FlatRow.closureMismatch? (rows : Array FlatRow) (hashes : ContentHashes)
    (importArts : NameMap ImportArtifacts) (moduleFilesOnly : Bool := false) : JobM (Option String) := do
  if rows.isEmpty then
    return if moduleFilesOnly then none else some "its record has no closure rows"
  let snap ← usageFactsSnapshot
  let mut toBind := #[]
  for row in rows do
    let some arts := importArts.find? row.module | continue
    if (moduleFilesOnly && !arts.isModuleSystem) || !row.hasData then continue
    if ← closureFindable snap row.module then toBind := toBind.push row.module
  readImports hashes importArts toBind
  for row in rows do
    let some arts := importArts.find? row.module
      | if ← closureFindable snap row.module then return some s!"{row.module} left the closure" else continue
    if moduleFilesOnly && !arts.isModuleSystem then continue
    unless row.hasData do continue
    match ImportView.of arts with
    | .plain => pure ()
    | .exported => if row.importAll then return some s!"{row.module} is loaded at its exported level now"
    | .private => unless row.importAll do return some s!"{row.module} is loaded with its private part now"
    unless ← closureFindable snap row.module do continue
    let some (_, imp) ← importUsage? hashes importArts row.module
      | return some s!"{row.module} has no usage key that binds its records"
    unless row.imports? == some imp.imports do return some s!"the header imports of {row.module} changed"
    unless row.table? == some imp.table do return some s!"the compiler-table digest of {row.module} changed"
  return none

@[inherit_doc FlatRow.closureMismatch?]
def UsageSidecar.flatClosureMismatch? (usage : UsageSidecar) (hashes : ContentHashes)
    (importArts : NameMap ImportArtifacts) (moduleFilesOnly : Bool := false) : JobM (Option String) :=
  FlatRow.closureMismatch? usage.closureFlat hashes importArts moduleFilesOnly

/-- `importUsageE?` without the decision's memo of it. -/
def importUsageEOnce? (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (m : Name) :
    JobM (Option UsageImport) := do
  let some arts := importArts.find? m | return none
  let some olean := arts.olean? | return none
  let some key ← readUsageSidecar UsekeySidecar usekeyVersion (olean.withExtension "usekey") | return none
  let some head := key.importerE? | return none
  unless (← contentHash hashes olean) == key.olean do return none
  hashes.viewReads.modify (· + 1)
  match ← BoundView.full? {head, exported := true, views := key.views, records := olean} with
  | .ok v => return some v
  | .error why =>
    logVerbose s!"usage cutoff: {m}: no exported view: {why}"
    return none

/--
The exported view (`UsekeySidecar.importerE?`) of importee `m`, a `module` file the closure (`importArts`) loads with
its private part, if its `.usekey` has one and records its `.olean`'s current bytes: what a compile that loaded it with
`import all` read in its public scope (`UsageSidecar.usedE` and the other reads of that view). The key is parsed once
per build state (`readUsageSidecar`), the `.olean` hashed once per decision (`contentHash`), and the view taken once per
decision (`ContentHashes.wholeViewsE`).
-/
def importUsageE? (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (m : Name) :
    JobM (Option UsageImport) := do
  hashes.viewQueries.modify (· + 1)
  if let some r := (← hashes.wholeViewsE.get)[m]? then return r
  hashes.viewNames.modify (·.insert m)
  let r ← importUsageEOnce? hashes importArts m
  hashes.wholeViewsE.modify (·.insert m r)
  return r

/-- A copy of the module name `n` that shares no object with it, for a name read from a compacted region that is freed
later. A module name has only string components (`modToFilePath`). -/
def copyName : Name → Name
  | .str p s => .str (copyName p) s.toSlice.copy
  | .num p k => .num (copyName p) k
  | .anonymous => .anonymous

/-- Frees `regions`, then returns `a`, which must not refer into them. Taking `a` makes callers compute it first. -/
@[noinline] def freeRegionsThen (regions : Array CompactedRegion) (a : α) : IO α := do
  for r in regions do unsafe CompactedRegion.free r
  return a

/--
The kernel constant names of the module whose `.olean` parts `load` reads, as name hashes (`Name.hash` of
`ModuleData.constNames` of the last part, the private level), and its direct imports, or `none`, with a warning, if
the parts cannot be read.
-/
def readKernelProvides (load : IO (Array (Lean.ModuleData × CompactedRegion))) :
    JobM (Option (Array UInt64 × Array Name)) := do
  match (← go.toBaseIO) with
  | .ok r => return some r
  | .error e =>
    logWarning s!"usage cutoff: {e}"
    return none
where
  go : IO (Array UInt64 × Array Name) := do
    let parts ← load
    -- built by `push` into new arrays: `Array.map` of an empty array returns that array, which is in a region
    let names := parts.back?.elim #[] (·.1.constNames)
    let hashes := names.foldl (·.push ·.hash) (Array.mkEmpty names.size)
    let imports := (parts[0]?.elim #[] (·.1.imports)).foldl (·.push <| copyName ·.module) #[]
    freeRegionsThen (parts.map (·.2)) (hashes, imports)

/-- A filter of the hashes of `claims` (`UsageDecide.kernelDuplicate?`): the bit `h &&& mask` of its bytes is set for
each claimed hash `h`, at least 32 bits per claim and at most `2 ^ 32` bits, so that most constants that are not claimed
are told apart by one bit instead of a lookup, and the low 32 bits of a hash (`UsageImport.kernelLows`) select the same
bit as the whole hash. -/
def claimFilter (claims : Std.HashMap UInt64 (Array Name)) : ByteArray × UInt64 := Id.run do
  let bits := min (2 ^ 32) (max 512 (32 * claims.size).nextPowerOfTwo)
  let mut b := ByteArray.emptyWithCapacity (bits / 8)
  for _ in [0:bits / 8] do
    b := b.push 0
  let mask := (bits - 1).toUInt64
  for (h, _) in claims do
    let i := ((h &&& mask) >>> 3).toNat
    b := b.set! i (b.get! i ||| ((1 : UInt8) <<< (h &&& 7).toUInt8))
  return (b, mask)

/-- Whether the claim filter `f` (`claimFilter`) may hold hash `h`: `false` only if no claim has it. -/
@[inline] def claimFilterMayHave (f : ByteArray × UInt64) (h : UInt64) : Bool :=
  f.1.get! ((h &&& f.2) >>> 3).toNat &&& ((1 : UInt8) <<< (h &&& 7).toUInt8) != 0

/-- Whether module `k`, bound to `imp`, declares a kernel constant that another module claims
(`UsageDecide.kernelDuplicate?`): the claim filter (`claimFilter`) tests the low bits of each constant's hash
(`UsageImport.kernelLows`), and only a constant it may hold is looked up. -/
def declaresClaimed (filter : ByteArray × UInt64) (claims : Std.HashMap UInt64 (Array Name)) (k : Name)
    (imp : UsageImport) : Bool := Id.run do
  let lows := imp.kernelLows.get
  for i in [0:lows.size] do
    if claimFilterMayHave filter lows[i]!.toUInt64 then
      if let some n := imp.provides.1[i]? then
        if claims[n.hash]?.any (·.any (· != k)) then return true
  return false

/--
The kernel constants, as name hashes, of each `module` file of `mods`, modules of the closure (`importArts`), in the
order of `mods` (`UsageDecide.Facts.modsysKernel`): those of the parts of its `.olean` that the decided module loads
(`ImportArtifacts.oleanParts`: the `.olean` alone at the exported level, every part at the private level;
`readKernelProvides`), or `none` for one whose parts cannot be read or no longer have the bytes the decision hashed
(`hashes`), and for every one with a Lean other than the one Lake was built with, whose data layout the reads assume.
They are kept per build and module state (`BuildContext.kernelProviders`), so that a later check does not read them
again; the modules no check of the build read yet are read in parallel, and their logs replayed in the order of `mods`.
-/
def modsysKernels (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (mods : Array Name) :
    JobM (Array (Option (Array UInt64))) := do
  unless (← getLeanInstall).githash == Lean.githash do return mods.map fun _ => none
  let kp := (← getBuildContext).kernelProviders
  let providers ← kp.atomically get
  -- the digest of a `module` file's state, from its `.olean` parts' hashes
  let partsDigest (hash : FilePath → JobM ModuleUsage.Digest) (parts : Array FilePath) : JobM ModuleUsage.Digest := do
    let mut e : ModuleUsage.Enc := {}
    for p in parts do
      e := e.digest (← hash p)
    return e.finish
  let read (x : Option (Name × ModuleUsage.Digest × Array FilePath)) : JobM (Option (Array UInt64)) := do
    let some (m, d, parts) := x | return none
    if let some hs := providers.modsys.find? (m, d) then return some hs
    if let some hs ← kp.atomically (return (← get).modsys.find? (m, d)) then return some hs
    let some (hs, _) ← readKernelProvides (readModuleDataParts parts) | return none
    -- the read opens the parts again: another workspace's build may have replaced them since the check hashed them
    unless (← partsDigest stampedDigest parts) == d do return none
    kp.atomically (modify fun s => { s with modsys := s.modsys.insert (m, d) hs })
    return some hs
  let mut todo := Array.mkEmpty mods.size
  for m in mods do
    match importArts.find? m with
    | some arts =>
      let parts := arts.oleanParts false
      if parts.isEmpty then
        todo := todo.push none
      else
        todo := todo.push (some (m, ← partsDigest (contentHash hashes) parts, parts))
    | none => todo := todo.push none
  (← parallelRuns todo read).mapM replayRun

/--
Each toolchain module that a fresh compile of the module imports, with its kernel constants as name hashes and the
modules its `.olean` imports (`UsageDecide.Facts.toolchainKernel`): those that its direct imports (`presetup`) and the
workspace modules of its closure (their `ModuleInput.imports`, from the module's cell when the build has one) name
outside the workspace, and
their imports (`ModuleData.imports`), transitively, as a non-`module` file imports every module its imports reach. Lean
finds such a module's `.olean` in the workspace's library directories (`getLeanPath`, which Lake passes as
`LEAN_PATH`) and then its own (`Lean.initSearchPath`), and reads its parts as an import does
(`Lean.readModuleDataPartsOfFile`). `none` if one cannot be found or read, or with a Lean other than the one Lake was
built with, whose data layout the reads assume. A toolchain module's constants and imports are kept per build
(`BuildContext.kernelProviders`), so a walk over modules a check of the build read before reads and logs nothing.
-/
def toolchainKernel (presetup : ModulePreSetup) (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) :
    JobM (Option (Array (Name × Array UInt64 × Array Name))) := do
  unless (← getLeanInstall).githash == Lean.githash do return none
  let outside (r : Array Name) (i : ModuleImport) := if i.module?.isNone then r.push i.module else r
  let (view, _) ← boundKeyed hashes importArts
  let snap ← getBuildStoreSnapshot
  let mut todo := presetup.directImports.foldl outside #[]
  for e in view.entries do
    let imports? ← match e.cell? with
      | some c => pure (if c.findable then some c.outside else none)
      | none => do
        let some mod ← findModule? e.name | pure none
        pure (some ((← (← fetchFrom snap mod.input).await).imports.foldl outside #[]))
    if let some imports := imports? then todo := todo ++ imports
  let kp := (← getBuildContext).kernelProviders
  let mut providers ← kp.atomically get
  let searchPath := (← getLeanPath) ++ [← getLeanLibDir]
  let mut seen : NameSet := {}
  let mut reached := #[]
  while h : 0 < todo.size do
    let m := todo.back
    todo := todo.pop
    if seen.contains m || importArts.contains m then continue
    seen := seen.insert m
    let mut cached := providers.toolchain.find? m
    if cached.isNone then
      providers ← kp.atomically get
      cached := providers.toolchain.find? m
    let read? ← match cached with
      | some read? => pure read?
      | none =>
        let read? ← match ← Lean.SearchPath.findWithExt searchPath "olean" m with
          | some olean => readKernelProvides (readModuleDataPartsOfFile olean)
          | none => pure none
        kp.atomically (modify fun s => { s with toolchain := s.toolchain.insert m read? })
        pure read?
    let some (hs, imports) := read? | return none
    reached := reached.push (m, hs, imports)
    todo := todo ++ imports
  return some reached

/--
The module's `.resolved` record at the sidecar path `file` (Lean writes it next to its `.usage`,
`Lean.ModuleUsage.encodeResolved`; Lake packs it, `Lake.UsagePack`), if
its bytes have the digest the `.usage` records (`UsageSidecar.resolvedDigest`, `Lean.ModuleUsage.Digest.ofBytes`) and
decode (`Lean.ModuleUsage.ResolvedTable.decode?`): `none` if it is missing, has other bytes, does not decode or is in a
pack that cannot be read as one. A record that the pack names by the build service's digest is fetched by that digest
(`fetchRecord?`), and is missing if it cannot be. Fails if a file exists but cannot be read. Only a check that needs the
recorded names reads it (`UsageDecide.resolvedChanges?`).
-/
def readResolvedSidecar (usage : UsageSidecar) (file : FilePath) : JobM (Option ModuleUsage.ResolvedTable) := do
  let bytes? ← match (← UsagePack.readSidecar file) with
    | .found bytes digest _ => pure (if digest == usage.resolvedDigest then some bytes else none)
    | .remote d _ => (·.map (·.1)) <$> fetchRecord? file d (some usage.resolvedDigest)
    | _ => pure none
  return bytes?.bind fun bytes => (ModuleUsage.ResolvedTable.decode? bytes).toOption

/--
What `Module.acceptUsekey` made of a compile of this process whose outputs the usage index records next
(`Module.indexUsage`): the hash of the key's bytes (`Hash.ofByteArray`), the name of the compile's usage-index entry
(`usageIndexName` of those bytes: the hash of the key without its `input`), and the compact record of the compile's
`.usage` that the compile wrote (`--usage-compact`), `none` if it wrote none. The index takes them instead of reading
the key and parsing the `.usage`, once it has checked that the key in the module's pack has that hash.
-/
public structure KeptKey where
  keyHash : Hash
  indexName : Hash
  compact? : Option UsagePack.PartData

/--
The keys this process's compiles made (`KeptKey`), by module: an entry is removed when the usage index takes it
(`takeKeptKey?`), and all are dropped once `maxKeptKeys` wait, so that compiles whose outputs no index takes cannot keep
their records for the whole build.
-/
builtin_initialize keptKeys : Std.Mutex (Std.HashMap Name KeptKey) ← Std.Mutex.new {}

/-- How many entries `keptKeys` holds at most. -/
def maxKeptKeys : Nat := 64

/-- What `Module.acceptUsekey` kept of module `m`'s compile in this process (`KeptKey`), which it removes, if the key
it made has the hash `keyHash`; `none` otherwise. -/
public def takeKeptKey? (m : Name) (keyHash : Hash) : BaseIO (Option KeptKey) := do
  let k? ← keptKeys.atomically (modifyGet fun s => (s[m]?, s.erase m))
  return k?.filter (·.keyHash == keyHash)

/-- `none`, for `Module.acceptUsekey`, after logging why `mod` gets no key under `LAKE_USAGE_CUTOFF_TRACE` with verbose
output, in the form of the decision lines (`usage cutoff: key M: none: REASON`): a module without a key compiles
whenever it is stale, so a refusal nobody sees turns the cutoff off for it and every module above it. -/
def refuseUsekey (mod : Module) (why : String) : JobM (Option ByteArray) := do
  if ← logsUsageCutoffRecords then logVerbose s!"usage cutoff: key {mod.name}: none: {why}"
  return none

/--
Whether a module's closure is checked row by row (`UsageSidecar.flatClosureMismatch?`, the `closureFlat` rows) instead of
composed from its direct imports' recorded closures (`closureHash`, `UsageDecide.edgesCurrent`): for a `module` file, when
its closure holds a `module` file (its artifacts have an `.olean.server`), since its import flags vary; for a
non-`module` file, when a direct import is a `module` file. A non-`module` file loads at the private level, where every
module it reaches loads with data and `importAll`, so its load order is its direct imports' load orders merged, which
their recorded closures (`closureDigest`) give; a `module` file's own record is of its own level, which is not what an
importer loads under it (design R5.7). A closure without a `module` file composes in either case.
-/
def flatClosure (presetup : ModulePreSetup) (importArts : NameMap ImportArtifacts) : Bool :=
  if presetup.isModule then importArts.any fun _ arts => arts.isModuleSystem
  else presetup.directImports.any fun i => (importArts.find? i.module).any (·.isModuleSystem)

/-- The format version of the part of a `.usekey` that Lean writes (`UsekeyPart`). -/
def usekeyPartVersion : Nat := 6

/--
The part of a module's `.usekey` that Lean writes in the module's compile (`--usekey`,
`Lean.ModuleUsage.writeUsekeyPart`; `doc/dev/usekey-part.md`, format 6): what the key takes from the compile's own
inputs and outputs. Its bytes are a header, one line of JSON. The importer views are a file of their own
(`--usekey-views`, the module's views record), which the header names by its digest (`views`), with each view's head.
The compact record of the `.usage` is a file of its own (`--usage-compact`). The part holds no digest of an import's
artifacts: Lake supplies those from the hashes it holds (`Module.acceptUsekey`), and no closure row: one digit of flags
per module of the compile's `importArts` and the digests of the rows with data (`KeyRows`).
-/
structure UsekeyPart where
  /-- The header's `rows`: per module of the compile's `importArts`, in its order, the flags of its closure row (`1` a
  row names it, `2` with data, `4` `importAll`, `8` with IR; `0` no row). -/
  rows : Array UInt8
  /-- `Enc` of the module, header-imports digest and compiler-table digest of each row with data, in `importArts`
  order (`rowsData`), and of those of them that are `module` files (`rowsDataModules`). -/
  rowsData : ModuleUsage.Digest
  rowsDataModules : ModuleUsage.Digest
  /-- Whether each row of the `.usage`'s `closureFlat` names a module of `importArts` and no module has two rows: if
  not, the key reads the rows of the `.usage` (`KeyRows`). -/
  rowsExact : Bool
  /-- Each entry of the `.usage`'s `extra` list, in its order: the module and the `moduleDigest` the compile imported,
  `none` if the compile has none. -/
  extra : Array (Name × Option ModuleUsage.Digest)
  /-- `flatClosure` as Lean computed it. -/
  flat : Bool
  /-- Each direct import's `closure` as the compile computed it (`UsageSidecar.importedClosures`). -/
  importedClosures : NameMap ModuleUsage.Digest
  /-- `Lean.ModuleUsage.fileDigest` of the `.olean` the compile wrote. -/
  olean : ModuleUsage.Digest
  /-- `Lean.ModuleUsage.Digest.ofBytes` of the `.olean` the compile wrote: the first 128 bits of its SHA-256, which a
  service record's digest of the `.olean` begins with. -/
  oleanSha : ModuleUsage.Digest
  /-- For a `module` file, `fileDigest` of its `.olean.server` and `.olean.private`. -/
  server? : Option ModuleUsage.Digest
  private? : Option ModuleUsage.Digest
  /-- Why the compile makes no key, if it makes none (`uncovered`: `uncovered?` of its closure is not among the
  `.usage`'s `digested`). -/
  refused? : Option String
  uncovered? : Option Name
  /-- `Lean.ModuleUsage.Digest.ofBytes` of the `.usage` the compile wrote. -/
  usage : ModuleUsage.Digest
  /-- The head of the private view (`importerHead`), with `importedClosures`: the key's `importer`. -/
  importer : ImportHead
  /-- The head of the exported view (`importerEHead`), for a `module` file with an exported view: the key's
  `importerE`. -/
  importerE? : Option ImportHead
  /-- The views record (`usekey.views`): its digest and the sizes of its views. -/
  views : ViewsRef

/-- The position of the first byte `10` (`\n`) of `b` from `i` on. -/
def findNewline (b : ByteArray) (i : Nat) : Option Nat :=
  if h : i < b.size then if b[i] == 10 then some i else findNewline b (i + 1) else none
termination_by b.size - i

/-- Reads the part `bytes` (`UsekeyPart`). An error if it is not one of this version (`usekeyPartVersion`), a field is
missing or has another type, or its size is not the one its header gives. -/
def UsekeyPart.read? (bytes : ByteArray) : Except String UsekeyPart := do
  let some nl := findNewline bytes 0 | throw "it has no header line"
  let some header := String.fromUTF8? (bytes.extract 0 nl) | throw "its header is not UTF-8"
  let j ← Json.parse header
  let version ← j.getObjValAs? Nat "version"
  unless version == usekeyPartVersion do throw s!"it has version {version}, not {usekeyPartVersion}"
  let importerSize ← j.getObjValAs? Nat "importer"
  let importerESize? ← j.getObjValAs? (Option Nat) "importerE"
  unless bytes.size == nl + 1 do throw "its size is not the one its header gives"
  let importedClosures := (← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "importedClosures").foldl
    (init := {}) fun m (n, d) => m.insert n.name d
  let head ← j.getObjValAs? ImportHead "importerHead"
  let headE? ← j.getObjValAs? (Option ImportHead) "importerEHead"
  let viewsDigest ← j.getObjValAs? ModuleUsage.Digest "views"
  let extra ← (← (← j.getObjVal? "extra").getArr?).mapM fun e => do
    let #[n, d] ← e.getArr? | throw s!"expected [name, moduleDigest], got {e.compress}"
    return ((← fromJson? (α := SidecarName) n).name, ← fromJson? (α := Option ModuleUsage.Digest) d)
  let rowsText ← j.getObjValAs? String "rows"
  let mut rows : Array UInt8 := Array.mkEmpty rowsText.utf8ByteSize
  for b in rowsText.toUTF8 do
    if (48 ≤ b && b ≤ 57 : Bool) then rows := rows.push (b - 48)
    else if (97 ≤ b && b ≤ 102 : Bool) then rows := rows.push (b - 87)
    else throw s!"its rows hold the byte {b}, not a hex digit"
  let uncovered? ← match ← j.getObjVal? "uncovered" with
    | .null => pure none
    | n => some <$> (·.name) <$> fromJson? (α := SidecarName) n
  return {
    rows, extra, importedClosures, uncovered?
    rowsData := ← j.getObjValAs? ModuleUsage.Digest "rowsData"
    rowsDataModules := ← j.getObjValAs? ModuleUsage.Digest "rowsDataModules"
    rowsExact := ← j.getObjValAs? Bool "rowsExact"
    flat := ← j.getObjValAs? Bool "flat"
    olean := ← j.getObjValAs? ModuleUsage.Digest "olean"
    oleanSha := ← j.getObjValAs? ModuleUsage.Digest "oleanSha"
    server? := ← j.getObjValAs? (Option ModuleUsage.Digest) "server"
    private? := ← j.getObjValAs? (Option ModuleUsage.Digest) "private"
    refused? := ← j.getObjValAs? (Option String) "refused"
    usage := ← j.getObjValAs? ModuleUsage.Digest "usage"
    importer := {head with importedClosures := importedClosures.foldl (fun a n d => a.push (n, d)) #[]}
    importerE? := headE?
    views := {digest := viewsDigest, importer := importerSize, importerE? := importerESize?}
  }

/--
The closure rows a key is made from (`Module.acceptUsekey`): the part's flags per module of `importArts` (`digits`,
`UsekeyPart.rows`, when `UsekeyPart.rowsExact`), or the `.usage`'s `closureFlat` rows (`rows`), which format 4's part
held.
-/
inductive KeyRows where
  | digits (flags : Array UInt8)
  | rows (rows : Array FlatRow)

/-- `FlatRow.loadedWithData?` of the rows: the modules the compile loaded with data, `none` without rows. -/
def KeyRows.loadedWithData? (r : KeyRows) (importArts : NameMap ImportArtifacts) : Option NameSet :=
  match r with
  | .rows rs => FlatRow.loadedWithData? rs
  | .digits flags => Id.run do
    if flags.all (· == 0) then return none
    let mut s : NameSet := {}
    let mut i := 0
    for (m, _) in importArts do
      if flags[i]?.any (· &&& 2 != 0) then s := s.insert m
      i := i + 1
    return some s

/-- `FlatRow.pins` of the rows: the key's pinned modules. -/
def KeyRows.pins (r : KeyRows) (importArts : NameMap ImportArtifacts) : Array (Name × Bool) :=
  match r with
  | .rows rs => FlatRow.pins rs importArts
  | .digits flags => Id.run do
    if flags.all (· == 0) then
      return importArts.foldl (init := #[]) fun ps m arts => if arts.isModuleSystem then ps.push (m, true) else ps
    let mut pins := #[]
    let mut i := 0
    for (m, arts) in importArts do
      let f := flags[i]?.getD 0
      i := i + 1
      unless arts.isModuleSystem && f &&& 1 != 0 do continue
      if f &&& 2 == 0 then pins := pins.push (m, true)
      else if f &&& 8 != 0 then pins := pins.push (m, false)
    return pins

/-- The key's `pins` value: the pins as `[[name, boolean], ...]`, each name as `nameToJson` gives it, the bytes format
4's part held. -/
def pinsJson (pins : Array (Name × Bool)) : Json :=
  .arr <| pins.map fun (m, whole) => .arr #[ModuleUsage.nameToJson m, toJson whole]

/--
The row check of a closure checked row by row (`FlatRow.closureMismatch?`) by the part's digests, without its rows:
`some none` if every row with data (only the `module` files', with `moduleFilesOnly`) is at its level (`importAll`), is
findable and has a binding (`importUsage?`) whose header-imports and compiler-table digests give the part's digest of
them (`UsekeyPart.rowsData`, `rowsDataModules`), so that each row holds; `some (some why)` for a part without rows, as
`FlatRow.closureMismatch?` decides it; `none` if one of these does not hold, and only the rows themselves can give the
check's verdict and its reason. The modules it compares are bound together (`readImports`), as the row check binds them.
-/
def KeyRows.digestCheck? (flags : Array UInt8) (part : UsekeyPart) (hashes : ContentHashes)
    (importArts : NameMap ImportArtifacts) (moduleFilesOnly : Bool) : JobM (Option (Option String)) := do
  if flags.all (· == 0) then
    return some (if moduleFilesOnly then none else some "its record has no closure rows")
  let snap ← usageFactsSnapshot
  let mut toBind := #[]
  let mut i := 0
  for (m, arts) in importArts do
    let f := flags[i]?.getD 0
    i := i + 1
    if f &&& 2 == 0 || (moduleFilesOnly && !arts.isModuleSystem) then continue
    let importAll := f &&& 4 != 0
    match ImportView.of arts with
    | .plain => pure ()
    | .exported => if importAll then return none
    | .private => unless importAll do return none
    unless ← closureFindable snap m do return none
    toBind := toBind.push m
  readImports hashes importArts toBind
  let mut e := ({} : ModuleUsage.Enc).nat toBind.size
  for m in toBind do
    let some (_, imp) ← importUsage? hashes importArts m | return none
    e := e.name m |>.opt (some imp.imports) ModuleUsage.Enc.digest |>.opt (some imp.table) ModuleUsage.Enc.digest
  let expected := if moduleFilesOnly then part.rowsDataModules else part.rowsData
  return if e.finish == expected then some none else none

/-- The `closureFlat` rows of the `.usage` whose bytes are `bytes`, if they have the digest `usage` (the part's
`UsekeyPart.usage`, `Lean.ModuleUsage.Digest.ofBytes`) and parse. -/
def usageRowsOf? (bytes : ByteArray) (usage : ModuleUsage.Digest) : Option (Array FlatRow) :=
  if ModuleUsage.Digest.ofBytes bytes != usage then none else
    match UsageSidecar.parse? bytes with
    | .ok (some u) => some u.closureFlat
    | _ => none

/--
The bytes of a `.usekey` with these fields (`doc/dev/usekey.md`), as `Json.compress` prints the key's object (its
members in the order of their keys, no whitespace), with the views' heads `importer` (with its imported closures) and
`importerE?`, `views`, the views record that holds the views, and `directClosureParts?`, the fold of the direct
imports' closure parts (LINUX-4034, `UsekeySidecar.directClosureParts?`). Without `input`, they are the text whose
`Hash.ofString` names the compile's usage-index entry (`usageIndexName`).
-/
def usekeyBytes (closure : ModuleUsage.Digest)
    (directClosureParts? : Option (ModuleUsage.Digest × Array ModuleUsage.Digest)) (extra : Array Json) (flat : Bool)
    (importer : ImportHead) (importerE? : Option ImportHead) (input? : Option Hash) (localHash : Hash)
    (log modsys olean : ModuleUsage.Digest) (pins : Json) (parts? : Option (ModuleUsage.Digest × ModuleUsage.Digest))
    (usage : ModuleUsage.Digest) (views : ViewsRef) : ByteArray :=
  let member (key : String) (value : Json) := s!",\"{key}\":{value.compress}".toUTF8
  s!"\{\"closure\":{(toJson closure).compress}".toUTF8 ++
    (match directClosureParts? with | some p => member "directClosureParts" (toJson p) | none => .empty) ++
    member "extra" (.arr extra) ++ member "flat" (toJson flat) ++
    member "importer" (importer.json true) ++
    (match importerE? with | some e => member "importerE" (e.json false) | none => .empty) ++
    (match input? with | some h => member "input" (toJson h.hex) | none => .empty) ++
    member "local" (toJson localHash.hex) ++ member "log" (toJson log) ++ member "modsys" (toJson modsys) ++
    member "olean" (toJson olean) ++ member "pins" pins ++
    (match parts? with
      | some (server, priv) => member "private" (toJson priv) ++ member "server" (toJson server)
      | none => .empty) ++
    member "usage" (toJson usage) ++ member "version" (toJson usekeyVersion) ++ member "views" views.json ++
    "}".toUTF8

/--
Makes the module's `.usekey` from `part?`, the bytes of the part of it that its compile wrote (`UsekeyPart`,
`--usekey`), and returns its bytes, which the caller packs with the `.usage` and the `.resolved` (`Lake.UsagePack`,
`Module.packUsageRecords`): the bytes of a key made from the `.usage` (`usekeyVersion` 28), without reading the
`.usage`. From the part: the digest of the `.usage` bytes, the hashes of the `.olean` (and, for a `module` file, of
its `.olean.server` and `.olean.private`), the pinned modules of the closure, whether the closure is checked row by row
(`flat`), the views of the `.usage` importers read, and for each `extra` module the `moduleDigest` the compile imported.
Lake adds what the part does not read (`doc/dev/usekey-part.md`, format 5: a read of an import's artifacts in the
compile would be one the key does not determine): the pins, from the part's closure rows (`KeyRows.pins`), the
`pinsHash` of the pinned modules' artifacts and the hash of each `extra` module's `.olean`, from the hashes it holds of
the artifacts it handed the compile (`contentHash`). It adds the
module's local trace hash, the input hash of the compile (`inputHash?`), so that a build that later keeps these outputs
for another input can name the compile that made them (`queueRemoteAlias`), the `closureHash` of its direct imports,
and `logDigest` of `log`, the compile's log as its trace will record it, read last, after anything this function logs.

The key must describe what the compile read, and another workspace can rebuild a shared dependency while the module
compiles. So Lake's `flatClosure` must be the part's; every direct import's `closure` (for a closure that is composed)
or every closure module's header and tables (for one checked row by row: by the part's digests of them,
`KeyRows.digestCheck?`, or, where those do not show every row to hold, `FlatRow.closureMismatch?` of the rows of the
`.usage`, whose bytes `usageBytes` gives), and every
`extra` module's `moduleDigest`, read now through `importUsage?`, must be what the compile imported, and, after a local
compile, the closure's `module` files must have the bytes they had before it (`modsysBefore?`, Lake's `modsysHash` of
them now). The compile's read record keys its reads of the imports' artifacts by the objects Lake hashed. A service
action's input root cannot change, and its digest names it. Makes no key (`none`) if not, or if the part is
missing, cannot be read or refuses (the `.usage` does not cover the closure), or if `importUsage?` accepts nothing for
a direct import or a workspace `extra` module, so the module is never skipped. A module compiled while a workspace
module of its closure that it read is untrusted — without a key binding its fields to its outputs
(`untrustedClosureModules`, of which `FlatRow.untrustedRead?` keeps those the compile loaded with data) — gets no key,
and it compiles the next time it is stale. That check is read twice: `untrustedBefore` is its result as the compile
started, and it is run again here, since another workspace can give that dependency an ordinary key while this module
compiles. With `keep`, it keeps what the usage index reads of the compile, the key's hash and entry name and
`compact?`, the compact record the compile wrote (`KeptKey`), so that the index does not read them again
(`Module.indexUsage`). The key requires matching source stamps from before the source was hashed and after the compile
(`sourceKeyMetadata?`), even if the old bytes were restored. With `roots?` (`memoRoots?`), the untrusted modules may
come from the build's memo (`untrustedClosureModules`). With `recorded?`, the digest a service run's record names for
each output, by its extension, the record must name the `.usage` and the `.olean` the compile wrote (the part's `usage`
and `oleanSha`, which their SHA-256 digests begin with), or there is no key. Counted in
`BuildContext.usageCutoffInFlight` while it runs (`countedInFlight`).
-/
public def Module.acceptUsekey (mod : Module) (presetup : ModulePreSetup) (importArts : NameMap ImportArtifacts)
    (part? : Option ByteArray) (log : JobM Log) (modsysBefore? : Option ModuleUsage.Digest) (untrustedBefore : Array Name)
    (inputHash? : Option Hash := none) (keep := false) (compact? : Option UsagePack.PartData := none)
    (roots? : Option (Array Module) := none) (recorded? : Option (String → Option String) := none)
    (usageBytes : JobM (Option ByteArray) := pure none) :
    JobM (Option ByteArray) := countedInFlight do
  let some stamp := presetup.srcStamp?
    | refuseUsekey mod "its source has no identity stamp from before it was hashed"
  let some mdata ← sourceKeyMetadata? presetup.srcFile
    | refuseUsekey mod "its source is not a regular file"
  unless sourceStampIdentity mdata == stamp do
    return ← refuseUsekey mod "its source's identity changed while it compiled"
  let some bytes := part?
    | refuseUsekey mod "its compile wrote no usage-key part"
  let part ← match UsekeyPart.read? bytes with
    | .ok part => pure part
    | .error e => return ← refuseUsekey mod s!"its usage-key part cannot be read: {e}"
  let flat := flatClosure presetup importArts
  unless part.flat == flat do
    return ← refuseUsekey mod "its compile checked its closure in another way than Lake does"
  if let some why := part.refused? then
    return ← refuseUsekey mod <| match why, part.uncovered? with
      | "uncovered", some m => s!"{m}, of its closure, had no digests when it compiled"
      | _, _ => s!"its compile refused a key: {why}"
  -- A service run's record must name the outputs the compile wrote: their SHA-256 begins with the part's digests
  if let some recorded := recorded? then
    let names (ext : String) (d : ModuleUsage.Digest) := (recorded ext).any (·.startsWith d.hex)
    unless names "usage" part.usage && names "olean" part.oleanSha && names "usekey.views" part.views.digest do
      return ← refuseUsekey mod "the run's record names other outputs than its compile wrote"
  -- The closure rows: the part's flags and digests; the `.usage`'s rows (`usageBytes`, which must be the bytes the
  -- part names) where the part does not hold them exactly, or where its digests do not show every row to hold
  let usageRows : JobM (Option (Array FlatRow)) := do
    if ← logsUsageCutoffRecords then logVerbose s!"usage cutoff: key {mod.name}: closure rows read from its .usage"
    return (← timedStep mod.name "wk.usageRows" usageBytes).bind (usageRowsOf? · part.usage)
  let rows ← if part.rowsExact then pure (KeyRows.digits part.rows) else
    match ← usageRows with
    | some rows => pure (KeyRows.rows rows)
    | none => return ← refuseUsekey mod "its .usage's closure rows cannot be read"
  if part.rowsExact && part.rows.size != importArts.size then
    return ← refuseUsekey mod "its usage-key part's rows are not those of its closure"
  let loaded? := if flat then rows.loadedWithData? importArts else none
  let hashes ← ContentHashes.new
  if let some before := modsysBefore? then
    unless (← timedStep mod.name "wk.modsys" <| modsysHash hashes importArts) == before do
      return ← refuseUsekey mod "a module-system file of its closure changed while it compiled"
  -- No key if the compile read an untrusted closure module (without a key binding its fields to its outputs):
  -- `untrustedBefore` is that check as the compile started, rechecked here, since another workspace can give that
  -- dependency an ordinary key while this module compiles. A module the compile did not load with data is not read.
  if let some m := untrustedReadIn? loaded? untrustedBefore then
    return ← refuseUsekey mod s!"{m}, of its closure, had no usage key when it started to compile"
  if let some m := untrustedReadIn? loaded? (← timedStep mod.name "wk.untrusted" <|
      untrustedClosureModules hashes importArts roots?) then
    return ← refuseUsekey mod s!"{m}, of its closure, has no usage key that binds its records to its .olean"
  let mismatch? ← timedStep mod.name "wk.flat" do
    match rows with
    | .rows rs => FlatRow.closureMismatch? rs hashes importArts (moduleFilesOnly := !flat)
    | .digits flags =>
      match ← KeyRows.digestCheck? flags part hashes importArts (!flat) with
      | some verdict => pure verdict
      | none => match ← usageRows with
        | some rs => FlatRow.closureMismatch? rs hashes importArts (moduleFilesOnly := !flat)
        | none => pure (some "its .usage's closure rows cannot be read")
  if let some why := mismatch? then
    return ← refuseUsekey mod s!"flat closure check: {why}"
  let some closure ← timedStep mod.name "wk.closure" <| if flat then closureHash hashes presetup importArts
      else closureHash hashes presetup importArts (importedClosures? := some part.importedClosures)
    | refuseUsekey mod "a direct import's closure is not the one it compiled against"
  let mut extra := #[]
  for (m, digest?) in part.extra do
    if (← findModule? m).isNone then continue
    let some (olean, imp) ← importUsage? hashes importArts m
      | return ← refuseUsekey mod s!"{m}, a module it used beyond its closure, has no usage key"
    unless digest? == some imp.moduleDigest do
      return ← refuseUsekey mod s!"{m}, a module it used beyond its closure, changed while it compiled"
    extra := extra.push <| Json.arr #[ModuleUsage.nameToJson m, toJson (← contentHash hashes olean),
      toJson imp.moduleDigest]
  let pins := rows.pins importArts
  let modsys ← timedStep mod.name "wk.pins" <| pinsHash hashes importArts pins
  let mut parts? : Option (ModuleUsage.Digest × ModuleUsage.Digest) := none
  if presetup.isModule then
    match part.server?, part.private? with
    | some server, some priv => parts? := some (server, priv)
    | _, _ => return ← refuseUsekey mod "its compile wrote no hashes of its .olean.server and .olean.private"
  -- each direct import's closure parts from its own record (LINUX-4034), the view its key binds (`BoundView.full?`):
  -- for a composed closure, `closureHash` above accepted only records whose `closure` is the one the compile
  -- imported, and that digest covers each module's order and table parts, so these parts are the ones of the closure
  -- the compile imported; a checked-row closure records none
  let directClosureParts? ← if flat then pure none else do
    let directs := UsageDecide.directModulesOf (presetup.directImports.map UsageDecide.Edge.ofModuleImport)
    let mut views : NameMap UsageImport := {}
    for m in directs do
      if let some (_, b) ← importUsage? hashes importArts m then
        if let .ok v ← b.full? then views := views.insert m v
    pure (UsageDecide.foldClosureParts directs fun m => (views.find? m).bind (·.closureParts?))
  let logD := logDigest (← log)
  let join (input? : Option Hash) :=
    usekeyBytes closure directClosureParts? extra flat part.importer part.importerE? input? presetup.localTrace.hash
      logD modsys part.olean (pinsJson pins) parts? part.usage part.views
  let key := join inputHash?
  if keep then
    let keyHash := Hash.ofByteArray key
    let indexName := if inputHash?.isNone then keyHash else
      -- the key is JSON text, so valid UTF-8; `keyHash` only if it were not, which names no entry the index reads
      (String.fromUTF8? (join none)).elim keyHash Hash.ofString
    -- a few entries at most: `Module.indexUsage` takes each one after the module's build, unless the build fails or
    -- does not cache; an entry no build takes is dropped at the next insert past `maxKeptKeys`
    keptKeys.atomically <| modify fun m =>
      (if m.size ≥ maxKeptKeys then {} else m).insert mod.name {keyHash, indexName, compact?}
  return some key

/--
What the usage index's pre-filter (`usagePrefilter`) reads of a cached compile's `.usage`: `noskip`, the names of
the `digested` modules, `used`, `extra` and `specLookups`, each as the `.usage` has it (`UsageSidecar`), in its order.
The usage index keeps it for each compile it records in a compact file (`PrefilterUsage.encode`), so that a lookup
decodes it instead of parsing the whole `.usage`, whose JSON costs the pre-filter most of its time.
-/
structure PrefilterUsage where
  noskip : Bool
  digested : Array Name
  used : Array (Name × Array (Name × ModuleUsage.Digest))
  extra : Array Name
  specLookups : Array (ModuleUsage.Digest × ModuleUsage.Digest)

/-- The parts of a `.usage` the usage index's pre-filter reads (`PrefilterUsage`). -/
def UsageSidecar.toPrefilter (u : UsageSidecar) : PrefilterUsage :=
  { noskip := u.noskip, digested := u.digested.map (·.1), used := u.used, extra := u.extra,
    specLookups := u.specLookups }

/-- `UsageSidecar.coversClosure`, from the names of the `digested` modules, in the `.usage`'s order. -/
def PrefilterUsage.coversClosure (usage : PrefilterUsage) (importArts : NameMap ImportArtifacts) : Bool :=
  Id.run do
    for (m, _) in importArts do
      unless (usage.digested.binSearch m Name.quickLt).isSome do return false
    return true

namespace PrefilterUsage

/-- The first bytes of a compact usage record (`encode`): `LKUP` and its format version, 2. `decode?` also reads
format 1, which has no header (`Header`). -/
def magic : ByteArray := "LKUP\x02".toUTF8

/-- The hash of the names of a record's `digested` modules, in its order (`Header`). -/
def digestedHash (ns : Array Name) : UInt64 := ns.foldl (init := 7) fun h n => mixHash h (hash n)

/-- The hash of a used module's name and of its constants' names, in the record's order (`Header`). -/
def usedKey (m : Name) (cs : Array (Name × ModuleUsage.Digest)) : UInt64 × UInt64 :=
  (hash m, cs.foldl (init := 11) fun h (c, _) => mixHash h (hash c))

/-- `digestsHash` of a used module's constants, one constant further: its digest, or `none` if the module does not
have the constant. -/
@[inline] def mixDigest (h : UInt64) : Option ModuleUsage.Digest → UInt64
  | some d => mixHash (mixHash h d.hi) d.lo
  | none => mixHash h 0x9e3779b97f4a7c15

/-- Where `digestsHash` starts. -/
def digestsSeed : UInt64 := 13

/-- The hash of the digests a record holds for a used module's constants, in its order (`Header`). -/
def digestsHash (cs : Array (Name × ModuleUsage.Digest)) : UInt64 :=
  cs.foldl (init := digestsSeed) fun h (_, d) => mixDigest h (some d)

/--
The header of a compact record of format 2 (`encode`): `noskip`, the hash of the `digested` names (`digestedHash`), and
per used module the hash of its name and constant names (`usedKey`) and of the constants' digests (`digestsHash`). A
lookup compares it with what its pre-filter found current for earlier candidates (`UsageMemo`, `headerRejects`)
before it reads anything else of the candidate. Equal values hash equal, so a header that differs from them shows a
record the pre-filter would reject.
-/
structure Header where
  noskip : Bool
  digested : UInt64
  used : Array (UInt64 × UInt64 × UInt64)

@[inline] def putU64 (b : ByteArray) (v : UInt64) : ByteArray :=
  b.push v.toUInt8 |>.push (v >>> 8).toUInt8 |>.push (v >>> 16).toUInt8 |>.push (v >>> 24).toUInt8
    |>.push (v >>> 32).toUInt8 |>.push (v >>> 40).toUInt8 |>.push (v >>> 48).toUInt8 |>.push (v >>> 56).toUInt8

@[inline] def putNat (b : ByteArray) (n : Nat) : ByteArray := putU64 b n.toUInt64

@[inline] def putDigest (b : ByteArray) (d : ModuleUsage.Digest) : ByteArray := putU64 (putU64 b d.hi) d.lo

/-- The names of a record, each once, a name's prefix before it: `ids` maps a name to its index from 1 (0 is the
anonymous name), and `table` holds, per name in index order, its prefix's index, then `0` and a string component's
length and UTF-8 bytes, or `1` and a number component. -/
structure NameTable where
  table : ByteArray := .empty
  count : Nat := 0
  ids : Std.HashMap Name Nat := {}

/-- `n`'s index in `s`, adding it and its prefixes, or `none` if a number component does not fit 64 bits. -/
partial def NameTable.intern (s : NameTable) : Name → Option (Nat × NameTable)
  | .anonymous => some (0, s)
  | n@(.str p c) => do
    if let some i := s.ids[n]? then return (i, s)
    let (pi, s) ← s.intern p
    let bytes := c.toUTF8
    let i := s.count + 1
    return (i, { table := (putNat (putNat s.table pi |>.push 0) bytes.size).append bytes, count := i,
                 ids := s.ids.insert n i })
  | n@(.num p k) => do
    if let some i := s.ids[n]? then return (i, s)
    guard (k < 2 ^ 64)
    let (pi, s) ← s.intern p
    let i := s.count + 1
    return (i, { table := putNat (putNat s.table pi |>.push 1) k, count := i, ids := s.ids.insert n i })

/--
The compact record of `u`, a `.usage` whose bytes have the digest `usage` (`ModuleUsage.Digest.ofBytes`), which
`decode?` reads back: `magic`, `usage`, `noskip`, the header's other fields (`Header`: the `digested` hash, then a
count and per used module its three hashes), the name table (`NameTable`), then `digested`, `used`, `extra` and
`specLookups`, each a count and its elements, names by their index. Every number is 64 bits, least significant byte
first. `none` if a name has a number component that does not fit 64 bits.
-/
def encode (u : PrefilterUsage) (usage : ModuleUsage.Digest) : Option ByteArray := do
  let mut s : NameTable := {}
  for n in u.digested do s := (← s.intern n).2
  for (m, cs) in u.used do
    s := (← s.intern m).2
    for (c, _) in cs do s := (← s.intern c).2
  for n in u.extra do s := (← s.intern n).2
  let id (n : Name) : Nat := s.ids.getD n 0
  let mut b := putDigest magic usage |>.push (if u.noskip then 1 else 0)
  b := putNat (putU64 b (digestedHash u.digested)) u.used.size
  for (m, cs) in u.used do
    let (moduleHash, namesHash) := usedKey m cs
    b := putU64 (putU64 (putU64 b moduleHash) namesHash) (digestsHash cs)
  b := putNat b s.count |>.append s.table
  b := putNat b u.digested.size
  for n in u.digested do b := putNat b (id n)
  b := putNat b u.used.size
  for (m, cs) in u.used do
    b := putNat (putNat b (id m)) cs.size
    for (c, d) in cs do b := putDigest (putNat b (id c)) d
  b := putNat b u.extra.size
  for n in u.extra do b := putNat b (id n)
  b := putNat b u.specLookups.size
  for (k, d) in u.specLookups do b := putDigest (putDigest b k) d
  return b

abbrev Dec := ReaderT ByteArray (StateT Nat (Except Unit))

@[inline] def byte : Dec UInt8 := do
  let bs ← read
  let i ← get
  if h : i < bs.size then set (i + 1); return bs[i] else throw ()

def u64 : Dec UInt64 := do
  let bs ← read
  let i ← get
  unless i + 8 ≤ bs.size do throw ()
  set (i + 8)
  let b (k : Nat) : UInt64 := (bs.get! (i + k)).toUInt64
  return b 0 ||| b 1 <<< 8 ||| b 2 <<< 16 ||| b 3 <<< 24 ||| b 4 <<< 32 ||| b 5 <<< 40 ||| b 6 <<< 48 |||
    b 7 <<< 56

@[inline] def nat : Dec Nat := (·.toNat) <$> u64

@[inline] def digest : Dec ModuleUsage.Digest := return ⟨← u64, ← u64⟩

/-- A count of elements each at least `width` bytes long, which the rest of the record can hold. -/
def count (width : Nat) : Dec Nat := do
  let n ← nat
  unless n * width ≤ (← read).size - (← get) do throw ()
  return n

/-- A record's first fields: whether it has a header (format 2, `magic`; format 1 has none), the digest of the
`.usage` it was made from, and `noskip`. -/
def start : Dec (Bool × ModuleUsage.Digest × Bool) := do
  for i in [0:magic.size - 1] do
    unless (← byte) == magic.get! i do throw ()
  let version ← byte
  let v2 := version == magic.get! (magic.size - 1)
  unless v2 || version == 1 do throw ()
  let usage ← digest
  let noskip ← match ← byte with
    | 0 => pure false
    | 1 => pure true
    | _ => throw ()
  return (v2, usage, noskip)

/-- The header's fields after `noskip` (`Header`). -/
def header (noskip : Bool) : Dec Header := do
  let digested ← u64
  let mut used : Array (UInt64 × UInt64 × UInt64) := #[]
  for _ in [0:← count 24] do used := used.push (← u64, ← u64, ← u64)
  return { noskip, digested, used }

/-- Whether `bytes` start with `magic`, as a record of the current format does. -/
def isCurrent (bytes : ByteArray) : Bool :=
  decide (magic.size ≤ bytes.size) && (List.range magic.size).all fun i => bytes.get! i == magic.get! i

def decoder : Dec (ModuleUsage.Digest × PrefilterUsage) := do
  let (v2, usage, noskip) ← start
  if v2 then
    discard u64
    let n ← count 24
    set ((← get) + 24 * n)
  let mut names : Array Name := #[.anonymous]
  for _ in [0:← count 10] do
    let p ← nat
    let some parent := names[p]? | throw ()
    match ← byte with
    | 0 =>
      let len ← count 1
      let i ← get
      let some c := String.fromUTF8? ((← read).extract i (i + len)) | throw ()
      set (i + len)
      names := names.push (.str parent c)
    | 1 => names := names.push (.num parent (← nat))
    | _ => throw ()
  let name : Dec Name := do
    let some n := names[← nat]? | throw ()
    return n
  let mut digested := #[]
  for _ in [0:← count 8] do digested := digested.push (← name)
  let mut used := #[]
  for _ in [0:← count 16] do
    let m ← name
    let mut cs := #[]
    for _ in [0:← count 24] do cs := cs.push ((← name), (← digest))
    used := used.push (m, cs)
  let mut extra := #[]
  for _ in [0:← count 8] do extra := extra.push (← name)
  let mut specLookups := #[]
  for _ in [0:← count 32] do specLookups := specLookups.push ((← digest), (← digest))
  unless (← get) == (← read).size do throw ()
  return (usage, { noskip, digested, used, extra, specLookups })

/-- The record `encode` wrote into `bytes`, with the digest of the `.usage` it was made from, or `none` if `bytes` are
not one. -/
def decode? (bytes : ByteArray) : Option (ModuleUsage.Digest × PrefilterUsage) :=
  match (decoder.run bytes).run' 0 with
  | .ok r => some r
  | .error _ => none

/-- The header (`Header`) of the record of format 2 at `file`, read without the rest of the file; `none` for a record
of format 1, or a file that cannot be read or does not start with a whole header. -/
def readHeader? (file : FilePath) : BaseIO (Option Header) := do
  let read : IO (Option Header) := do
    let h ← IO.FS.Handle.mk file .read
    let fixed ← h.read (magic.size + 16 + 1 + 16).toUSize
    let lead : Dec Nat := do
      let (v2, _, _) ← start
      unless v2 do throw ()
      discard u64
      nat
    let .ok n := (lead.run fixed).run' 0 | return none
    unless fixed.size + 24 * n ≤ (← file.metadata).byteSize.toNat do return none
    let whole : Dec Header := do
      let (_, _, noskip) ← start
      header noskip
    let .ok hdr := (whole.run (fixed ++ (← h.read (24 * n).toUSize))).run' 0 | return none
    return some hdr
  match ← read.toBaseIO with
  | .ok header? => return header?
  | .error _ => return none

end PrefilterUsage

/--
The compact record (`PrefilterUsage.encode`) of the `.usage` record at the sidecar path `path` (`Lake.UsagePack`), a
cached compile's that a usage index entry names, or `none` if it cannot be read or parsed, or has another format
version (it is then never read in its place).
-/
public def compactUsage? (path : FilePath) : BaseIO (Option ByteArray) := do
  let .ok (some bytes) ← (UsagePack.readSidecarBytes? path).toBaseIO | return none
  let .ok (some usage) := UsageSidecar.parse? bytes | return none
  return usage.toPrefilter.encode (ModuleUsage.Digest.ofBytes bytes)

/--
The compact record in `bytes` (`compactUsage?`) if it decodes and was made from a `.usage` with the digest
`usage`, the one the compile's key records: the only record any reader takes. With `current`, only a record of the
current format (`PrefilterUsage.isCurrent`). `none` otherwise.
-/
def decodeCompactUsage? (bytes : ByteArray) (usage : ModuleUsage.Digest) (current := false) :
    Option PrefilterUsage := do
  guard (!current || PrefilterUsage.isCurrent bytes)
  let (from_, record) ← PrefilterUsage.decode? bytes
  if from_ == usage then some record else none

/-- What a read of a usage-index entry's compact record found (`readCompactUsage?`). -/
inductive CompactRead where
  /-- The record, made from the `.usage` the key names. -/
  | found (record : PrefilterUsage)
  /-- No record that a reader takes: no file, or bytes that are not a usable record. -/
  | absent
  /-- A record the build service holds (`UsagePack.compactRef?`) that could not be fetched, or whose bytes are not a
  usable record made from that `.usage`. -/
  | unfetched

/--
The compact record at `compactFile` (`compactUsageToWrite?`, `Lake.Cache.writeUsageIndex`) if it decodes and was made
from a `.usage` with the digest `usage` (`decodeCompactUsage?`). A record that the build service holds, which the file
names by its digest (`UsagePack.compactRef?`), is fetched by that digest now (`fetchRecord?`); one that cannot be
fetched, or whose bytes are not such a record, is `unfetched`, which the caller takes as a miss.
-/
def readCompactUsage? (compactFile : FilePath) (usage : ModuleUsage.Digest) (current := false) :
    JobM CompactRead := do
  let .ok bytes ← (IO.FS.readBinFile compactFile).toBaseIO | return .absent
  let some d := UsagePack.compactRef? bytes
    | return (match decodeCompactUsage? bytes usage current with | some r => .found r | none => .absent)
  let some (fetched, _) ← fetchRecord? compactFile d none | return .unfetched
  match decodeCompactUsage? fetched usage current with
  | some r => return .found r
  | none =>
    logVerbose s!"{compactFile}: the build service's compact record is not one made from the `.usage` its key names"
    return .unfetched

/--
Whether the usage index has a compact record a reader takes at `compactFile` for the compile whose `.usekey` is at
`usekeyFile`: one the build service holds, which the file names by its digest (`UsagePack.compactRef?`; the entry's
name binds the key, and a reader checks the record when it fetches it, `readCompactUsage?`), or one in the current
format that decodes and was made from the `.usage` that key names. An unusable one (e.g., a file a crash left empty
after its rename, or one damaged since) is never read, and one of format 1 has no header for a lookup to compare
(`headerRejects`), so the index writes either again (`Module.indexUsage`). Every compile and every hit asks, and a
fresh compile has no record, so it answers that before it reads the key, and it reads the key without the build's
shared sidecar cache (`readUsageSidecar`), whose insert under one mutex the question would otherwise add to each of
them.
-/
public def hasCompactUsage (compactFile usekeyFile : FilePath) : BaseIO Bool := do
  let .ok compact ← (IO.FS.readBinFile compactFile).toBaseIO | return false
  if (UsagePack.compactRef? compact).isSome then return true
  let .ok (some bytes) ← (UsagePack.readSidecarBytes? usekeyFile).toBaseIO | return false
  let .ok (some key) := parseUsageSidecar.parse UsekeySidecar usekeyVersion bytes | return false
  return (decodeCompactUsage? compact key.usage (current := true)).isSome

/--
Reads what the usage index's pre-filter (`usagePrefilter`) reads of a cached compile's `.usage`: from the compile's
compact record at `compactFile` (`compactUsage?`), if it decodes and was made from a `.usage` with the digest `usage`,
the one the compile's key records (`readCompactUsage?`, which fetches a record the build service holds); else from the
`.usage` at `usageFile`, without checking its digest, fetched by the build service's digest if its pack names it so
(`fetchRecord?`). Both give the same values while the cached `.usage` has the bytes its key names; the check that decides
(`Module.usageVerdict`) reads it by that digest. `none` if neither can be read, or the `.usage` cannot be parsed or has
another format version, and, with no read of the `.usage`, if the compact record is one the build service holds that
cannot be fetched or is not usable: the candidate is then a miss, never a match.
-/
def readCandidateUsage? (compactFile usageFile : FilePath) (usage : ModuleUsage.Digest) :
    JobM (Option PrefilterUsage) := do
  match ← readCompactUsage? compactFile usage with
  | .found record => return some record
  | .unfetched => return none
  | .absent => pure ()
  let bytes? ← match ← (UsagePack.readSidecar usageFile).toBaseIO with
    | .ok (.found bytes ..) => pure (some bytes)
    | .ok (.remote d _) => (·.map (·.1)) <$> fetchRecord? usageFile d none
    | _ => pure none
  let some bytes := bytes? | return none
  let .ok (some u) := UsageSidecar.parse? bytes | return none
  return some u.toPrefilter

/-- How far a cached compile got in the usage index's pre-filter (`usagePrefilter`). -/
public inductive UsagePrefilter
  /-- Rejected on its `.usekey`, before its `.usage` was read. -/
  | key
  /-- Rejected after its `.usage` was read. -/
  | usage
  /-- Passed, with the hash of the `.olean` its `.usekey` records (`UsekeySidecar.olean`). -/
  | passed (olean : ModuleUsage.Digest)

/--
What one usage-index lookup's pre-filter (`usagePrefilter`) found of the module's current imports, to which the
lookup compares later candidates' record headers (`PrefilterUsage.Header`, `headerRejects`): the hashes of the
records' `digested` names that do not cover the closure, and per hash of a used workspace module's name and constant
names (`PrefilterUsage.usedKey`), the hash of those constants' current digests (`PrefilterUsage.digestsHash`), for
the modules the pre-filter compared before it rejected or passed a candidate. It holds nothing for a module outside
the workspace or one `importee?` gives nothing for, so a header that names them is compared on its other modules
only.
-/
public structure UsageMemo where
  uncovered : Std.HashSet UInt64 := {}
  digests : Std.HashMap (UInt64 × UInt64) UInt64 := {}

/--
Whether the header of the compact record at `compactFile` (`PrefilterUsage.Header`) shows a record the pre-filter
(`usagePrefilter`) rejects, by `memo`, what it found current for earlier candidates: one with `noskip`, one whose
`digested` names do not cover the closure, or one that records other digests for a used module's constants. It only
rejects: `false` for a record of format 1, one whose header cannot be read, and one whose modules `memo` does not
hold; with an empty `memo` it reads nothing. A false header can cost a candidate, never pass one. A file that names a
record the build service holds (`UsagePack.compactRef?`) starts with no record's magic, so it has no header here: the
check fetches nothing and leaves the record to the pre-filter, which fetches it once (`readCompactUsage?`).
-/
public def headerRejects (compactFile : FilePath) (memo : UsageMemo) : BaseIO Bool := do
  if memo.uncovered.isEmpty && memo.digests.isEmpty then return false
  let some h ← PrefilterUsage.readHeader? compactFile | return false
  if h.noskip || memo.uncovered.contains h.digested then return true
  return h.used.any fun (m, names, digests) => (memo.digests[(m, names)]?).any (· != digests)

/--
The usage index's pre-filter of a cached compile of the module, whose `.usekey` and `.usage` are `usekeyFile` and
`usageFile` and whose compact record of that `.usage` is `compactFile` (`readCandidateUsage?`): whether it may pass
the cutoff's check (`Module.usageVerdict`) against the module's current imports (`importArts`). It only rejects, and
it binds no importee: it compares the importees as `importee? m` gives them (the module's own bindings,
`ContentHashes`, or else the build's views, `UsageView`), and hashes no `.olean`; the check, which every accept
passes, reads them again. It looks at the importees the check binds. In order: the key's local inputs; a direct import
whose closure the decision found changed (`ContentHashes.changedImport`), whose closure the candidate's key must
record; the key's `closure` against the fold of the direct imports' recorded closures, which is the decision's own
`closureHash` once its check computed it (`ContentHashes.closure`). A candidate rejected on either of
these two fails the check, which folds the same closures. Then the `.usage`, which must have no `noskip`,
cover the closure, and record for each constant it used from a workspace module the digest that module's `.usage`
records, for each workspace `extra` module the `moduleDigest` and, unless it is a module-system file (pinned by
`modsys`), the `.olean` hash its `.usekey` records, and for its specialization-cache lookups the providers in the
closure; last, the key's `modsys` against the closure's (`modsysHash`). That hash costs a stamp of every file of the
closure's module-system modules, most of the pre-filter's own time, and a module whose lookup finds no match computes
it for its compile anyway (`usekeyBefore`), into the same `hashes`: compared last, it costs a candidate rejected on
its `.usage` nothing. It notes in `memo` whether the `.usage`'s `digested` names cover the closure and the current
digests of each used workspace module's constants it compares (`UsageMemo`).
-/
public def usagePrefilter (presetup : ModulePreSetup) (importArts : NameMap ImportArtifacts) (hashes : ContentHashes)
    (importee? : Name → JobM (Option (Option ModuleUsage.Digest × BoundView)))
    (usekeyFile usageFile compactFile : FilePath) (memo : IO.Ref UsageMemo) :
    JobM UsagePrefilter := do
  let some key ← readUsageSidecar UsekeySidecar usekeyVersion usekeyFile | return .key
  if key.localHash != presetup.localTrace.hash then return .key
  -- A direct import whose closure the decision found changed rejects a candidate that imported another closure of it,
  -- and the decision's own closure digest, if its check computed it, is the one the candidate's check compares
  if let some (m, current) ← hashes.changedImport.get then
    let recorded := key.importedClosure? m
    if current.isNone || current != recorded then return .key
  let closure ← match (← hashes.closure.get) with
    | some closure => pure closure
    | none => foldClosureHash presetup fun m => return (← importee? m).map (·.2.closure)
  unless closure == some key.closure do return .key
  let some usage ← readCandidateUsage? compactFile usageFile key.usage | return .usage
  if usage.noskip then return .usage
  -- A closure checked row by row (`flatClosure`) needs digests only of the modules its compile loaded with data, which the
  -- compact record does not keep: the check decides (`UsageSidecar.uncoveredModule?`), and the pre-filter only rejects.
  unless key.flat || usage.coversClosure importArts do
    memo.modify fun s => { s with uncovered := s.uncovered.insert (PrefilterUsage.digestedHash usage.digested) }
    return .usage
  -- A module outside the workspace is a toolchain module, pinned by the Lean githash in `localTrace`.
  for (m, consts) in usage.used do
    if (← findModule? m).isNone then continue
    let some (_, b) ← importee? m | return .usage
    let .ok imp ← b.full? | return .usage
    let (current, same) := consts.foldl (init := (PrefilterUsage.digestsSeed, true)) fun (h, same) (c, d) =>
      let d? := imp.own.find? c
      (PrefilterUsage.mixDigest h d?, same && d? == some d)
    memo.modify fun s => { s with digests := s.digests.insert (PrefilterUsage.usedKey m consts) current }
    unless same do return .usage
  for m in usage.extra do
    if (← findModule? m).isNone then continue
    let some (oleanHash, digest) := key.extra.find? m | return .usage
    let some (keyOlean?, imp) ← importee? m | return .usage
    unless imp.moduleDigest == digest && keyOlean?.all (· == oleanHash) do return .usage
  unless usage.specLookups.isEmpty do
    let providers ← specProvidersIn (usage.specLookups.map (·.1)) importArts
      fun m => do
        let some (_, b) ← importee? m | return none
        return (← b.full?).toOption.map (·.specKeys)
    unless providers == some usage.specLookups do return .usage
  unless (← pinsHash hashes importArts key.pins) == key.modsys do return .usage
  return .passed key.olean
