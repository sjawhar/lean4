/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Infos
public import Lake.Build.Facets
public import Lake.Build.Job.Basic

/-! # Fingerprints of build results

The build graph that the resident Lake process keeps (`Lake.Resident.Graph`) returns a derived facet's
job of an earlier build only where each key that its function fetched gives a result with the same
fingerprint: a hash of the result's value and of its job's state (log, action, flags, times and trace,
with the trace's inputs). Each hash covers every field of its type.
-/

open System Lean

namespace Lake.Resident.Fingerprint

@[inline] def mix (h x : UInt64) : UInt64 :=
  mixHash h x

@[inline] def ofOption (f : α → UInt64) : Option α → UInt64
  | none => 11
  | some a => mix 13 (f a)

@[inline] def ofArray (f : α → UInt64) (as : Array α) : UInt64 :=
  as.foldl (fun h a => mix h (f a)) (hash as.size)

def ofNameMap (f : α → UInt64) (m : NameMap α) : UInt64 := Id.run do
  let mut h : UInt64 := 17
  for (name, a) in m do
    h := mix (mix h (hash name)) (f a)
  return h

def ofMTime (t : MTime) : UInt64 :=
  let t : IO.FS.SystemTime := t
  mix (hash t.sec) (hash t.nsec)

partial def ofTrace (t : BuildTrace) : UInt64 :=
  mix (mix (mix (mix (hash t.caption) t.hash.val) (ofMTime t.mtime)) (ofArray ofTrace t.inputs)) 19

def ofModule (mod : Module) : UInt64 :=
  hash mod.key

def ofPackage (pkg : Package) : UInt64 :=
  hash pkg.keyName

def ofHeader (header : ModuleHeader) : UInt64 :=
  mix (ofArray hash header.imports) (hash header.isModule)

def ofModuleImport (imp : ModuleImport) : UInt64 :=
  mix (hash imp.toImport) (ofOption ofModule imp.module?)

def ofInput (input : ModuleInput) : UInt64 :=
  mix (mix (mix (mix (hash input.path) (ofTrace input.trace)) (ofHeader input.header))
    (ofArray ofModuleImport input.imports)) (ofOption hash input.srcStamp?)

def ofImportArts (arts : ImportArtifacts) : UInt64 :=
  ofArray (ofArray hash) arts.toArrays

def ofImportInfo (info : ModuleImportInfo) : UInt64 :=
  mix (mix (mix (mix (mix (mix (mix (ofNameMap ofImportArts info.directArts) (ofTrace info.trace))
    (ofTrace info.transTrace)) (ofTrace info.metaTransTrace)) (ofTrace info.allTransTrace))
    (ofTrace info.legacyTransTrace)) (ofTrace info.irSigTrace)) (ofTrace info.irSigTransTrace)

def ofExportInfo (info : ModuleExportInfo) : UInt64 :=
  mix (mix (mix (ofTrace info.srcTrace) (ofImportArts info.arts)) (ofTrace info.artsTrace))
    (ofTrace info.transTrace)

def ofMetaExportInfo (info : ModuleMetaExportInfo) : UInt64 :=
  mix (mix (mix (mix (mix (mix (mix (mix (ofExportInfo info.toModuleExportInfo)
    (ofTrace info.metaArtsTrace)) (ofTrace info.irSigArtsTrace)) (ofImportArts info.allArts))
    (ofTrace info.allArtsTrace)) (ofTrace info.metaTransTrace)) (ofTrace info.allTransTrace))
    (ofTrace info.legacyTransTrace)) (ofTrace info.irSigTransTrace)

def ofArtifact (art : Artifact) : UInt64 :=
  mix (mix (mix (mix (mix (mix art.hash.val (hash art.ext)) (hash art.path)) (hash art.name))
    (ofMTime art.mtime)) (hash art.cacheSkipped)) 23

def ofOutputArts (arts : ModuleOutputArtifacts) : UInt64 :=
  let opt := ofOption ofArtifact
  mix (mix (mix (mix (mix (mix (mix (mix (mix (mix (mix (mix (mix (mix (mix (hash arts.isModule)
    (ofArtifact arts.olean)) (opt arts.oleanServer?)) (opt arts.oleanPrivate?)) (ofArtifact arts.ilean))
    (opt arts.irSig?)) (opt arts.ir?)) (opt arts.c?)) (opt arts.bc?)) (opt arts.ltar?)) (opt arts.usepack?))
    (opt arts.usage?)) (opt arts.resolved?)) (opt arts.usekey?)) (ofOption (·.val) arts.keptFrom?))
    (hash arts.untraced)

partial def ofDynlib (lib : Dynlib) : UInt64 :=
  mix (mix (mix (mix (hash lib.path) (hash lib.name)) (hash lib.plugin)) (ofArray ofDynlib lib.deps))
    (ofArray ofDynlib lib.runtimeOnlyDeps)

def ofOptionValue : LeanOptionValue → UInt64
  | .ofString s => mix 1 (hash s)
  | .ofBool b => mix 2 (hash b)
  | .ofNat n => mix 3 (hash n)

def ofLeanOptions (opts : LeanOptions) : UInt64 :=
  ofNameMap ofOptionValue opts.values

def ofPreSetup (setup : ModulePreSetup) : UInt64 :=
  mix (mix (mix (mix (mix (mix (mix (mix (mix (mix (mix (mix (ofTrace setup.trace)
    (ofTrace setup.irSigTrace)) (ofTrace setup.localTrace)) (ofMTime setup.srcMTime))
    setup.srcHash.val) (hash setup.srcFile)) (ofOption hash setup.srcStamp?)) (hash setup.isModule))
    (ofArray ofModuleImport setup.directImports)) (ofNameMap ofImportArts setup.directImportArts))
    (ofArray ofDynlib setup.plugins)) (ofArray ofDynlib setup.dynlibs)) (ofLeanOptions setup.leanOptions)

def ofLinkInfo (info : ModuleLinkInfo) : UInt64 :=
  mix (mix (ofArray hash info.args) (ofArray hash info.objs)) (ofArray ofDynlib info.libs)

def ofLevel : LogLevel → UInt64
  | .trace => 1 | .info => 2 | .warning => 3 | .error => 4

def ofAction : JobAction → UInt64
  | .unknown => 1 | .reuse => 2 | .replay => 3 | .unpack => 4 | .fetch => 5 | .check => 6 | .build => 7

def ofState (s : JobState) : UInt64 :=
  let log := ofArray (fun e => mix (ofLevel e.level) (hash e.message)) s.log.entries
  mix (mix (mix (mix (mix (mix (mix (mix log (ofAction s.action)) (hash s.wantsRebuild))
    (hash s.canceled)) (ofTrace s.trace)) (hash s.buildTime)) (hash s.slotPrio)) (hash s.slotWait))
    (hash s.built)

def ofResult {α : Type} (f : α → UInt64) : JobResult α → UInt64
  | .ok a s => mix (mix 1 (f a)) (ofState s)
  | .error e s => mix (mix 2 (hash e.val)) (ofState s)

/-- The result `r` of the facet `f` as one of the facet `facet`'s output type. -/
@[inline] def facetResult {f : Name} (facet : Name) [i : FamilyOut FacetOut facet α] (h : f = facet)
    (r : JobResult (FacetOut f)) : JobResult α :=
  cast (by subst h; exact congrArg JobResult i.fam_eq) r

/-- The fingerprint of a result of the facet `f`, by the output type that Lake declares for `f`; `none`
for another facet, whose job's data kind `ofKind` reads. -/
def ofFacet (f : Name) (r : JobResult (FacetOut f)) : Option UInt64 :=
  if h : f = Module.inputFacet then some <| ofResult ofInput (facetResult _ h r)
  else if h : f = Module.elabArtsFacet then some <| ofResult ofOutputArts (facetResult _ h r)
  else if h : f = Module.irArtsFacet then some <| ofResult ofOutputArts (facetResult _ h r)
  else if h : f = Module.leanArtsFacet then some <| ofResult ofOutputArts (facetResult _ h r)
  else if h : f = Module.headerFacet then some <| ofResult ofHeader (facetResult _ h r)
  else if h : f = Module.importsFacet then some <| ofResult (ofArray ofModule) (facetResult _ h r)
  else if h : f = Module.transImportsFacet then some <| ofResult (ofArray ofModule) (facetResult _ h r)
  else if h : f = Module.precompileImportsFacet then
    some <| ofResult (ofArray ofModule) (facetResult _ h r)
  else if h : f = Module.importInfoFacet then some <| ofResult ofImportInfo (facetResult _ h r)
  else if h : f = Module.presetupFacet then some <| ofResult ofPreSetup (facetResult _ h r)
  else if h : f = Module.exportInfoFacet then some <| ofResult ofExportInfo (facetResult _ h r)
  else if h : f = Module.metaExportInfoFacet then some <| ofResult ofMetaExportInfo (facetResult _ h r)
  else if h : f = Module.importArtsFacet then some <| ofResult ofImportArts (facetResult _ h r)
  else if h : f = Module.importAllArtsFacet then some <| ofResult ofImportArts (facetResult _ h r)
  else if h : f = Module.depTraceFacet then some <| ofResult ofTrace (facetResult _ h r)
  else if h : f = Module.depHashFacet then some <| ofResult (·.val) (facetResult _ h r)
  else if h : f = Module.linkInfoExportFacet then some <| ofResult ofLinkInfo (facetResult _ h r)
  else if h : f = Module.linkInfoNoExportFacet then some <| ofResult ofLinkInfo (facetResult _ h r)
  else if h : f = LeanLib.modulesFacet then some <| ofResult (ofArray ofModule) (facetResult _ h r)
  else if h : f = Package.defaultModulesFacet then some <| ofResult (ofArray ofModule) (facetResult _ h r)
  else if h : f = Package.depsFacet then some <| ofResult (ofArray ofPackage) (facetResult _ h r)
  else if h : f = Package.transDepsFacet then some <| ofResult (ofArray ofPackage) (facetResult _ h r)
  else if h : f = Module.dynlibFacet then some <| ofResult ofDynlib (facetResult _ h r)
  else if h : f = LeanLib.sharedFacet then some <| ofResult ofDynlib (facetResult _ h r)
  else if h : f = ExternLib.dynlibFacet then some <| ofResult ofDynlib (facetResult _ h r)
  else if h : f = LeanLib.extraDepFacet then some <| ofResult (fun () => 29) (facetResult _ h r)
  else if h : f = Package.extraDepFacet then some <| ofResult (fun () => 29) (facetResult _ h r)
  else none

/-- The result `r` of the data kind `n` as one of the data kind `kind`'s type. -/
@[inline] def dataResult {n : Name} (kind : Name) [i : FamilyOut DataType.{0} kind α] (h : n = kind)
    (r : JobResult (DataType.{0} n)) : JobResult α :=
  cast (by subst h; exact congrArg JobResult i.fam_eq) r

/-- The data kinds of configurations (`Lake.Build.Infos`): a fetch of such a target of a loaded workspace
gives the same configuration. -/
def configKinds : Array Name :=
  #[`module, `package, `lean_lib, `lean_exe, `extern_lib, `input_file, `input_dir]

/-- The fingerprint of a result by its job's data kind, if it names one; a configuration by its key. -/
def ofKind {α : Type} (key : BuildKey) (kind : OptDataKind α) (r : JobResult α) : Option UInt64 :=
  if h : kind.isAnonymous then none else
  let r : JobResult (DataType.{0} kind.name) := cast (congrArg JobResult (kind.eq_data_type h)) r
  if hk : kind.name = `unit then some <| ofResult (fun () => 29) (dataResult _ hk r)
  else if hk : kind.name = `bool then some <| ofResult (α := Bool) hash (dataResult _ hk r)
  else if hk : kind.name = `filepath then some <| ofResult (α := FilePath) hash (dataResult _ hk r)
  else if hk : kind.name = `dynlib then some <| ofResult ofDynlib (dataResult _ hk r)
  else if configKinds.contains kind.name then some <| ofResult (fun _ => hash key) r
  else none

/-- The fingerprint of the result of `job`, which is done, if its type has one. -/
public def ofJob (info : BuildInfo) (job : Job (BuildData info.key)) : Option UInt64 :=
  let key := info.key
  match info, job with
  | .facet _ _ _ f, job => ofFacet f job.task.get <|> ofKind key job.kind job.task.get
  | .target .., job => ofKind key job.kind job.task.get

end Lake.Resident.Fingerprint
