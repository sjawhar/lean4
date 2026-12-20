import Lean
import Lake
import Std

/-!
Census of the seal (LINUX-2693). Lake never keeps a module whose import closure reaches a module of
`Lean.sealedDataModules` through `import all` (`Lake.Module.sealBreach?`). Five checks over **every module the toolchain
ships** keep that sound. The modules are the `.olean` files of the toolchain's `lib/lean`, not a list of prefixes: each
top-level module (a root: `Init`, `Std`, `Lean`, `Lake`, `LakeMain`, `LeanChecker`, `LeanExport`, `LeanIR`, `Leanc`, and
any other) is imported in a `lean` process of its own, then any module no root reaches. The census fails loudly when it
finds no module, misses one of those nine roots, or leaves a module unscanned, and it prints the roots it found, so a new
root shows up in its output.

S is the private declarations through which code gets import data without a record (V2 requires a record for every
read code makes of an import): those whose type or value mentions `SealedData` (or its implementation), the private
natives (`@[extern]` or `@[implemented_by]`) whose type mentions a sealed type (`SealedData`, `ImportedConsts`,
`ModuleData`, `EnvironmentHeader`), and the unrecorded readers of import-derived state (`unrecordedSeeds`), closed under
"a private declaration of any shipped module whose value mentions a member of S, or whose `implemented_by` target is
one". The toolchain ships S as `Lean.sealedDataReaders` and its C symbols as `Lean.sealedDataSymbols`: a compile that
names a member (or binds one of the symbols with `@[extern]`) writes it in its usage record (`sealedReads`), and Lake
keeps neither that module nor any importer of it.

1. **The list is complete.** Every member of S lies in a module of `sealedDataModules`. This check fails when a module
   that unseals is missing from the list: run without `Lean.Util.ModuleUsage`, it reports that module.
2. **Toolchain modules are exempt only while their public surface records.** Lake cannot mark a toolchain module it does
   not build, so every public declaration whose code calls a member of S, or whose `implemented_by` target is one, must
   be in `allowed`, with its reason. A toolchain module that `import all`s a sealed module and exposes a public raw
   reader fails this check.
3. **The list is closed under `import all`.** The loader passes private access along a chain of `import all` edges, so
   every shipped module whose header `import all`s a listed module must be listed too. Run without `Lean.Attributes`
   (which `import all`s `Lean.Environment`), it reports that module.
4. **Public natives over a sealed type are inventoried.** Every public `@[extern]` or `@[implemented_by]` declaration
   whose type mentions a sealed type is in `allowed`, with its reason: C code is not visible to checks 1 and 2.
5. **Private state is a reader or explained.** Every private extension or reference declaration of a listed module is
   a member of S or in `stateExplained`, with why reading it gives no import data without a record.

The shipped lists equal S and its symbols (the symbol stem, the boxed stem, and the export and extern names of each
member), and every seed exists.

Not covered: what C code reads through an `Environment` or `Kernel.Environment` argument, and reading a module's data
from its `.olean` file (`readModuleData`, `CompactedRegion.read`), which is outside the cutoff's guarantee as
`include_str` is.

Planted failures, in this file (outside every listed module), one for each rule: the private `plantedRaw` (check 1),
the private native `plantedPrivateNative` (check 1, through the native seed), the public `plantedPublic`, which calls
`plantedRaw` (check 2), the public `plantedOpaque`, implemented by an unsealing declaration (check 2, through the
`implemented_by` edge alone), the module `Planted.Forwarder`, an `import all` edge into the list that is added to the
scanned edges (check 3), the public native `plantedNative` (check 4), the private reference `plantedRef` (check 5, with
this file's module taken as listed), and `plantedRawNat`, a private helper whose type mentions no sealed type, which S
must reach through its value.
-/

open Lean Elab Command

open Lean Elab Term in
/-- The private declaration `n` of module `m`, elaborated by name: the planted readers reach the private
`SealedData.get` so. -/
elab "census_priv% " m:ident n:ident : term =>
  elabTerm (mkIdent (mkPrivateNameCore m.getId.eraseMacroScopes n.getId.eraseMacroScopes)) none

/-- A private declaration that unseals, outside every module of `sealedDataModules` (check 1's planted failure). -/
private def plantedRaw (s : Lean.SealedData Nat) : Nat := (census_priv% Lean.ConstTrie Lean.SealedData.get) s

/-- A public declaration whose code calls an unsealing declaration (check 2's planted failure). -/
def plantedPublic (s : Lean.SealedData Nat) : Nat := plantedRaw s + 1

/-- A private native over a sealed type (check 1's planted failure through the native seed). -/
@[extern "lean_census_planted_private_native"]
private opaque plantedPrivateNative : Lean.ImportedConsts Unit → Nat

/-- A private unsealing declaration whose type mentions no sealed type. -/
private def plantedRawNat (n : Nat) : Nat := plantedRaw (Lean.SealedData.mk n)

/-- A public declaration linked to an unsealing one by its `implemented_by` edge alone (check 2's planted failure). -/
@[implemented_by plantedRawNat]
opaque plantedOpaque : Nat → Nat

/-- A private reference outside every list (check 5's planted failure, with this file's module taken as sealed). -/
private noncomputable opaque plantedRef : IO.Ref Nat

/-- A public native over a sealed type (check 4's planted failure). -/
@[extern "lean_census_planted_native"]
opaque plantedNative : Lean.SealedData Nat → Nat

/-! The IR rule's planted cases, each with a control (LINUX-2693's architect, condition 4). -/

/-- A constructor-shaped declaration that unseals: in S. -/
private def PlantedHeader.mk (s : Lean.SealedData (Array Nat)) : Nat :=
  ((census_priv% Lean.ConstTrie Lean.SealedData.get) s).size
/-- Its control, which unseals nothing: not in S. -/
private def PlantedHeader.mkCtl (_ : Lean.SealedData (Array Nat)) : Nat := 0

/-- A declaration that hands the unsealing cast on as a closure: in S. -/
private def plantedClosure : Lean.SealedData Nat → Nat := census_priv% Lean.ConstTrie Lean.SealedData.get
/-- Its control, a closure that unseals nothing: not in S. -/
private def plantedClosureCtl : Lean.SealedData Nat → Nat := fun _ => 0

/-- The unsealing body of `plantedImplOnly`. -/
private def plantedImplBody (s : Lean.SealedData Nat) : Nat := (census_priv% Lean.ConstTrie Lean.SealedData.get) s
/-- A declaration that reaches the cast only through its `implemented_by` target: in S. -/
@[implemented_by plantedImplBody] private opaque plantedImplOnly (s : Lean.SealedData Nat) : Nat
/-- The body of its control, which unseals nothing. -/
private def plantedImplCtlBody (_ : Lean.SealedData Nat) : Nat := 0
/-- Its control: not in S. -/
@[implemented_by plantedImplCtlBody] private opaque plantedImplCtl (s : Lean.SealedData Nat) : Nat

/-- A declaration that reaches the cast only through the compiler's specialization of `List.foldl` for its lambda: in
S. -/
private def plantedSpec (xs : List (Lean.SealedData Nat)) : Nat :=
  xs.foldl (fun acc s => acc + (census_priv% Lean.ConstTrie Lean.SealedData.get) s) 0
/-- Its control, the same fold over a lambda that unseals nothing: not in S. -/
private def plantedSpecCtl (xs : List (Lean.SealedData Nat)) : Nat := xs.foldl (fun acc _ => acc + 1) 0

/-- A structure with a `SealedData` field: its constructor and its projection unseal nothing, so neither is in S. -/
structure PlantedBox where
  val : Lean.SealedData Nat

/-! Planted recording readers for check 6, allowed in the census's run of this file: each names a member of S. -/

/-- Inlinable: check 6 reports it. -/
@[inline] def plantedInlineReader (s : Lean.SealedData Nat) : Nat := (census_priv% Lean.ConstTrie Lean.SealedData.get) s
/-- Specializable (an instance parameter, so the compiler stores a specialization entry), not inlinable: check 6
reports it. -/
@[noinline] def plantedSpecReader {m : Type → Type} [Monad m] (s : Lean.SealedData Nat) : m Nat :=
  pure ((census_priv% Lean.ConstTrie Lean.SealedData.get) s)
/-- The control: neither inlinable nor specializable, so check 6 passes it. -/
@[noinline, nospecialize] def plantedGoodReader {m : Type → Type} [Monad m] (s : Lean.SealedData Nat) : m Nat :=
  pure ((census_priv% Lean.ConstTrie Lean.SealedData.get) s)

/-- An unsafe declaration that casts out of `SealedData` outside the two casts (check 7's planted failure). -/
private unsafe def plantedCast (s : Lean.SealedData Nat) : Nat := unsafeCast s

/-- An inlinable declaration, planted as a seed (check 7's planted failure on a seed's attributes). -/
@[inline] private def plantedInlineSeed (s : Lean.SealedData Nat) : Nat := plantedRaw s

-- census:shared:begin (the scan copies this part into each subprocess)
/--
The public declarations allowed to call an unsealing declaration (a member of S), each with why it passes no imported
data past the seal without a record: the record call it makes, or that it reads nothing out of the seal (it builds a
sealed value, transforms a view into a view, or is an eliminator that hands on a still-sealed value). File:line at the
commit that last changed this list. A public caller outside this list fails check 2; a caller that reads without recording is
a defect to fix, not an entry here.
-/
def allowed : List (Name × String) := [
  -- recording readers
  (`Lean.EnvironmentHeader.moduleData, "records noteUsageHeaders and noteFoundAll, Environment.lean:233-234"),
  (`Lean.EnvironmentHeader.moduleDataRaw, "is `moduleData`, Environment.lean:238-239"),
  (`Lean.ModuleData.entries, "records noteModuleEntries, Environment.lean:168-169"),
  (`Lean.Environment.allImportedConsts, "records noteFoundAll, Environment.lean:336-337"),
  (`Lean.Environment.const2ModIdx, "records noteAllResolved, Environment.lean:1137-1140"),
  (`Lean.Environment.getKernelDeclarersIfOther?, "records noteResolved, Environment.lean:2151-2154"),
  (`Lean.ImportedConsts.find?, "records noteFound, ConstTrie.lean:574-575"),
  (`Lean.ImportedConsts.foldlM, "records noteFoundAll, ConstTrie.lean:769-770"),
  (`Lean.ImportedConsts.containsResolvedNative, "native (ConstTrie.lean:586-587), which records lean_usage_note_resolved before the lookup, const_cache.cpp:526-527"),
  (`Lean.ImportedConsts.containsResolved, "is containsResolvedNative or containsResolvedImpl, both recording noteResolved, ConstTrie.lean:594-596 and 583"),
  (`Lean.ImportedConsts.findConstCached?, "calls findEntryCached? (ConstTrie.lean:496-497), whose native records lean_usage_record_found before the lookup, const_cache.cpp:514-515"),
  (`Lean.Environment.findImportedRaw?, "calls findEntryCached? (Environment.lean:2180-2181), whose native records lean_usage_record_found before the lookup, const_cache.cpp:514-515"),
  (`Lean.Kernel.Environment.getModuleIdxFor?, "records noteResolved around modIdxCached?, Environment.lean:374-375"),
  -- public natives over a sealed type (check 4)
  (`Lean.ImportedConsts.dropCache, "native (ConstTrie.lean:395-396): empties the root's cache field in place and returns Unit, reading nothing, const_cache.cpp:605-611"),
  -- builders and transformers: they read nothing out of the seal
  (`Lean.ModuleData.withEntries, "seals new entries (`.mk`), Environment.lean:172-173"),
  (`Lean.SealedData.mk, "seals a value, ConstTrie.lean:259-260"),
  (`Lean.mkEmptyEnvironment, "builds an empty header, Environment.lean:2194-2203"),
  (`Lean.finalizeImport, "the loader: seals the loaded module data (`moduleDataSealed := .mk moduleData`), Environment.lean:3389"),
  (`Lean.Environment.setMainModule, "copies the header with another mainModule, Environment.lean:1531-1533"),
  (`Lean.Kernel.Environment._private_1, "the default header (`private_decl% {}`, Environment.lean:332), with moduleDataSealed := .mk #[] (Environment.lean:227)"),
  (`Lean.ImportedConsts.empty, "builds the empty view, ConstTrie.lean:358"),
  (`Lean.ImportedConsts.mkMerged, "builds a view from views, ConstTrie.lean:381"),
  (`Lean.ImportedConsts.withCache, "wraps a view's root in a cached root, ConstTrie.lean:387"),
  (`Lean.ImportedConsts.mergeModuleTreesLazy, "builds a view from module trees (the loader), ConstTrie.lean:704"),
  (`Lean.ImportedConsts.modifyAt, "replaces a subview, returning a view, ConstTrie.lean:732"),
  (`Lean.ImportedConsts.forceExpanded, "forces lazy nodes, returning a view, ConstTrie.lean:750"),
  -- eliminators: they hand on the field's `SealedData` value, still sealed (`SealedData.get` stays private)
  (`Lean.EnvironmentHeader.casesOn, "eliminator of EnvironmentHeader (Environment.lean:184): moduleDataSealed stays sealed"),
  (`Lean.EnvironmentHeader.recOn, "eliminator of EnvironmentHeader (Environment.lean:184): moduleDataSealed stays sealed"),
  (`Lean.ImportedConsts.casesOn, "eliminator of ImportedConsts (ConstTrie.lean:346): root stays sealed"),
  (`Lean.ImportedConsts.recOn, "eliminator of ImportedConsts (ConstTrie.lean:346): root stays sealed"),
  -- recording readers (public callers of the raw accessors)
  (`Lean.EnvExtension.getState, "implemented by getStateUnsafe, which records noteUsageState before the raw read, \
    Environment.lean:2066-2069, 2085-2086"),
  (`Lean.PersistentEnvExtension.getState, "records recordStateRead, Environment.lean:2462-2465"),
  (`Lean.PersistentEnvExtension.exportedEntries, "records recordStateRead, Environment.lean:2710-2712"),
  (`Lean.PersistentEnvExtension.exportedEntriesForOutput, "records recordStateRead, Environment.lean:2716-2718"),
  (`Lean.PersistentEnvExtension.getModuleEntries, "records noteUsageModule while usage reads are on, \
    Environment.lean:2384-2387"),
  (`Lean.PersistentEnvExtension.getModuleIREntries, "records noteUsageModule while usage reads are on, \
    Environment.lean:2391-2394"),
  (`Lean.PersistentEnvExtension.findModuleEntries, "records noteUsageDecl or noteUsageModule while usage reads are \
    on, Environment.lean:2406-2418"),
  (`Lean.Environment.getImportedKernelDuplicates, "records noteAllResolved, Environment.lean:2175-2176"),
  (`Lean.Environment.isNamespace, "records noteNamespaceRead, Namespace.lean:72-73"),
  (`Lean.Environment.registerNamespace, "records noteNamespaceRead before it reads, Namespace.lean:65-66"),
  (`Lean.TagAttribute.hasTag, "records noteUsageDecl for an imported declaration; otherwise reads the module's own \
    state, which holds no imported entry (addImportedFn, Attributes.lean:192), Attributes.lean:234-238"),
  (`Lean.ParametricAttribute.getParamFromExt?, "records noteUsageDecl for an imported declaration; otherwise reads \
    the module's own state (addImportedFn, Attributes.lean:279), Attributes.lean:315-327"),
  (`Lean.EnumAttributes.getValue, "records noteUsageDecl for an imported declaration; otherwise reads the module's \
    own state (addImportedFn, Attributes.lean:364), Attributes.lean:400-407"),
  (`Lean.TagDeclarationExtension.isTagged, "records noteUsageDecl for an imported declaration; otherwise reads the \
    module's own state (addImportedFn, EnvExtension.lean:131), EnvExtension.lean:158-164"),
  (`Lean.MapDeclarationExtension.find?, "records noteUsageDecl for an imported declaration; otherwise reads the \
    module's own state (addImportedFn, EnvExtension.lean:191), EnvExtension.lean:226-234"),
  (`Lean.MapDeclarationExtension.contains, "records noteUsageDecl for an imported declaration; otherwise reads the \
    module's own state (addImportedFn, EnvExtension.lean:191), EnvExtension.lean:236-241"),
  (`Lean.Compiler.LCNF.getDeclCore?, "calls findExtEntryByName?, which records noteFound \
    (LCNF/Basic.lean:1275-1285), PhaseExt.lean:153-154"),
  (`Lean.Compiler.LCNF.getSigCore?, "calls findExtEntryByName?, which records noteFound (LCNF/Basic.lean:1275-1285), \
    PhaseExt.lean:156-157"),
  (`Lean.Compiler.LCNF.getSpecEntryCore?, "calls findExtEntryByName?, which records noteFound \
    (LCNF/Basic.lean:1275-1285), SpecInfo.lean:275-276"),
  (`Lean.Compiler.LCNF.UnreachableBranches.getFunctionSummary?, "calls findExtEntryByName?, which records noteFound \
    (LCNF/Basic.lean:1275-1285), ElimDeadBranches.lean:312-313"),
  (`Lean.IR.findEnvDecl, "calls findExtEntryByName?, which records noteFound (LCNF/Basic.lean:1275-1285), \
    CompilerM.lean:145-146"),
  (`Lean.Compiler.LCNF.Specialize.findSpecCache?, "records recordSpecLookup of the key before it reads the cache, \
    Specialize.lean:63-65"),
  (`Lean.Meta.Match.Extension.getMatcherInfo?, "records noteFound, MatcherInfo.lean:144-149"),
  (`Lean.Meta.SynthInstance.getInstances, "records noteUsageInstance of the class before it reads, \
    SynthInstance.lean:217-218"),
  (`Lean.Meta.isInstanceCore, "records noteFound, Instances.lean:368-370"),
  (`Lean.Meta.getInstancePriority?, "records noteFound, Instances.lean:375-377"),
  (`Lean.Meta.getInstanceAttrKind?, "records noteFound, Instances.lean:380-382"),
  (`Lean.isClass, "records noteFound, Class.lean:79-80"),
  (`Lean.getOutParamPositions?, "records noteFound, Class.lean:83-84"),
  (`Lean.getOutLevelParamPositions?, "records noteFound, Class.lean:93-94"),
  (`Lean.getStructureInfo?, "records noteFound for an imported structure; otherwise reads the module's own state \
    (addImportedFn, Structure.lean:93), Structure.lean:141-145"),
  (`Lean.isDeclMeta, "records noteFound for an imported declaration; otherwise reads the module's own state \
    (addImportedFn, MetaAttr.lean:39), MetaAttr.lean:49-62"),
  (`Lean.declMetaEntries, "reads module i's entries through getModuleEntries, which records \
    (Environment.lean:2384-2387); otherwise the module's own state (addImportedFn, MetaAttr.lean:39), \
    MetaAttr.lean:73-76"),
  (`Lean.collectAxioms, "looks each imported declaration up through ExportedAxiomsState.find?, which records \
    noteFound, CollectAxioms.lean:130-133, 201-206"),
  (`Lean.ScopedEnvExtension.activateScoped, "records noteUsageScope when the extension's module arrays need records \
    (usagePolicy.moduleEntries), ScopedEnvExtension.lean:317-320; the others are whole cross-module tables, which \
    the closure digest covers (Environment.lean:1731-1734); returns an environment"),
  (`Lean.getReducibilityStatusCore, "records noteFound for an imported declaration's core status, \
    ReducibilityAttrs.lean:93; reducibilityExtraExt, whose state it reads unrecorded, is a whole cross-module table \
    (moduleEntries := false, ReducibilityAttrs.lean:75-78), which the closure digest covers \
    (Environment.lean:1731-1734; ModuleUsage.lean:564), ReducibilityAttrs.lean:87-97"),
  -- readers of the module's own data, or of nothing: they hand no imported data to the caller (public callers of the raw accessors)
  (`Lean.Environment.getModulePackage?, "the module's own package: the import gives the extension its initial state \
    (addImportedFn, ModPkgExt.lean:29), ModPkgExt.lean:65-66"),
  (`Lean.SimplePersistentEnvExtension.getEntries, "the module's own entries: the state's first component, which the \
    import leaves empty (EnvExtension.lean:64), EnvExtension.lean:91-93"),
  (`Lean.MapDeclarationExtension.insert, "checks the module's own state for its own declaration (addImportedFn, \
    EnvExtension.lean:191) and returns an environment, EnvExtension.lean:209-222"),
  (`Lean.TagDeclarationExtension.tag, "checks the module's own state for its own declaration (addImportedFn, \
    EnvExtension.lean:131) and returns an environment, EnvExtension.lean:144-156"),
  (`Lean.ScopedEnvExtension.popScope, "pops the extension's scope stack and returns an environment, \
    ScopedEnvExtension.lean:233-237"),
  (`Lean.registerStructure, "checks the module's own structure state (addImportedFn, Structure.lean:93) and returns \
    an environment, Structure.lean:118-129"),
  (`Lean.setStructureParents, "reads the module's own structure state (addImportedFn, Structure.lean:93) for its own \
    structure and adds an entry, Structure.lean:135-138"),
  (`Lean.storeExportedAxioms, "stores the module's own entries, read from its own state, and returns an environment, \
    CollectAxioms.lean:188-192"),
  (`Lean.storedExportedAxioms?, "the module's own stored entries, CollectAxioms.lean:197-198"),
  (`Lean.declMetaExportedEntries, "the module's own exported entries, MetaAttr.lean:90-91"),
  (`Lean.addIndirectExtraModUses, "adds the extra module use of each imported module that gave the declaration a \
    non-local attribute and records it for the usage data; those uses are the read's only effect, and it returns the \
    environment alone (indirectModUseIdxs, ExtraModUses.lean:41-44, 126-141)"),
  (`Lean.Environment.forceLazyImportedViews, "forces the lazy views and returns an environment, \
    Environment.lean:1555-1568"),
  (`Lean.ModuleUsage.localDigests, "the digests of the module's own declarations (ownNodes), \
    ModuleUsage.lean:440-441"),
  (`Lean.ModuleUsage.setLocalDigests, "stores the module's own digests and table record for the usage writer and \
    returns an environment, ModuleUsage.lean:846-854"),
  (`Lean.ModuleUsage.LocalCompiled.ofEnv, "the module's own IR declarations and new instance entries, \
    ModuleUsage/Compiled.lean:313-320"),
  (`Lean.ModuleUsage.attrsEnc, "encodes a declaration's attributes from the module's own states (which hold no \
    imported entry) and from recording getters, ModuleUsage/Compiled.lean:375-388"),
  (`Lean.ModuleUsage.entriesEnc, "encodes a declaration's compiler entries from the module's own states \
    (addImportedFn, LCNF/PhaseExt.lean:93, 138) and from recording getters, ModuleUsage/Compiled.lean:444-457"),
  (`Lean.ModuleUsage.compiledNames, "the names in the module's own compiler states (addImportedFn, \
    LCNF/PhaseExt.lean:93, 138; SpecInfo.lean:118; ElimDeadBranches.lean:294), ModuleUsage/Compiled.lean:429-436"),
  -- drivers and file readers (public callers of the raw accessors)
  (`Lean.Elab.runFrontend, "the frontend driver: it runs the imports' initializers (Frontend.lean:433) and digests \
    the module's own declarations for the usage writer (Frontend.lean:472-473), and hands neither to elaborated code"),
  (`Lean.runInitAttrsForModules, "returns IO Unit: it runs the imported modules' initializers for an --incr-load \
    snapshot, InitAttr.lean:213-219"),
  (`Lean.readModuleData, "reads an .olean file, not the environment's imports, Environment.lean:2661-2662 (a direct \
    read of an .olean is outside the cutoff's guarantee)"),
  (`Lean.readModuleDataParts, "reads .olean files, not the environment's imports, Environment.lean:2648-2656 (a \
    direct read of an .olean is outside the cutoff's guarantee)"),
  (`Lean.readModuleDataPartsOfFile, "reads .olean files, not the environment's imports, Environment.lean:3005-3015 \
    (a direct read of an .olean is outside the cutoff's guarantee)"),
  (`Lean.saveModuleData, "writes an .olean file and returns IO Unit, Environment.lean:2658-2659"),
  (`Lean.saveModuleDataParts, "writes .olean files and returns IO Unit, Environment.lean:2633-2642"),
  -- recording readers (round 2: public callers of the new seeds)
  (`Lean.EnvExtension.modifyState, "records noteUsageState (usageStateWrapper) before it hands the state to f, \
    Environment.lean:1982-1986"),
  (`Lean.PersistentEnvExtension.modifyState, "records recordStateRead before it hands the state to f, \
    Environment.lean:2493-2497"),
  -- readers of the module's own data, or of nothing: they hand no imported data to the caller (round 2: public callers of the new seeds)
  (`Lean.EnvExtension.setState, "replaces the state with the caller's value through a fixed callback that ignores \
    the old state, Environment.lean:1992-1994"),
  (`Lean.PersistentEnvExtension.setState, "replaces the state field with the caller's value through a fixed \
    callback, Environment.lean:2468-2470"),
  (`Lean.SimplePersistentEnvExtension.setState, "a fixed callback keeps the local-entry list and replaces the rest \
    with the caller's value; no imported state reaches the caller, EnvExtension.lean:109-110"),
  (`Lean.PersistentEnvExtension.addEntry, "hands the state to the extension's own registered addEntryFn, \
    Environment.lean:2428-2434; what it makes reaches code only through getters that record, or through the export, \
    which records a read of the imported state (usageStateExporter, Environment.lean:2594)"),
  (`Lean.registerEnvExtension, "registers a new extension, refused after initialization \
    (Environment.lean:2121-2122); it touches only that extension's index"),
  (`Lean.registerPersistentEnvExtensionWithPolicyUnsafe, "registers a new persistent extension at initialization and \
    sets the read policy of that new extension's index alone (registerUsageExtensionNative ext.idx, \
    Environment.lean:2591-2593)"),
  (`Lean.registerPersistentEnvExtensionUnsafe, "registerPersistentEnvExtensionWithPolicyUnsafe with the default \
    policy, Environment.lean:2608-2612"),
  (`Lean.ModuleUsage.prepareReadRecording, "registers the fixed list of digested tables (digestedOwnTables and \
    exportedAxiomsExt, ModuleUsage.lean:72-74); a caller cannot choose the list"),
  -- recording switches that can only add records (round 2: public callers of the new seeds)
  (`Lean.enableUsageRecording, "switches recording on, UsedByChecks.lean:41-43"),
  (`Lean.usageRecordingEnabled, "reads the recording flag, UsedByChecks.lean:46-47"),
  (`Lean.recordUsedName, "adds a name to the recorded set while recording is on, UsedByChecks.lean:69-70"),
  (`Lean.usedNames, "returns the names recorded, which the usage writer writes, UsedByChecks.lean:73-74"),
  (`Lean.recordSpecLookup, "adds a key while recording is on, UsedByChecks.lean:81-82"),
  (`Lean.lookedUpSpecKeys, "returns the keys recorded, UsedByChecks.lean:85-86"),
  (`Lean.recordCompilerCode, "sets the flag that makes every digested import an extra use of the module (fails \
    closed), UsedByChecks.lean:257-258"),
  (`Lean.compilerCodeSeen, "reads that flag, UsedByChecks.lean:261-262"),
  (`Lean.withPluginLoading, "sets the plugin flag for the duration of act and clears it after; while it is set a \
    resolved name records compiler code (ResolveName.lean:47), so it only adds records, UsedByChecks.lean:268-270"),
  (`Lean.pluginLoading, "reads the plugin flag, UsedByChecks.lean:274-275"),
  (`Lean.recordHintsIfCompiling, "adds hints inside a compile, UsedByChecks.lean:294-295"),
  (`Lean.compileHints, "returns the hints recorded, UsedByChecks.lean:298-299"),
  (`Lean.recordDeclConsts, "adds a declaration's constants while recording is on, UsedByChecks.lean:340-341"),
  (`Lean.recordedDeclConsts, "returns the declaration constants recorded, UsedByChecks.lean:344-345"),
  (`Lean.extraModUsesByChecks, "returns the extra module uses recorded, ExtraModUses.lean:105-106"),
  (`Lean.recordExtraModUseCore, "adds an extra module use, ExtraModUses.lean:108-117"),
  (`Lean.recordExtraModUse, "adds an extra module use, ExtraModUses.lean:126-131"),
  -- the usage writer itself
  (`Lean.ModuleUsage.writeUsage, "the usage writer: it returns `IO Unit` (ModuleUsage.lean:1552-1554), and its only \
    outputs are the files it writes, `.resolved`, `.bodyreads` and `.usage` (ModuleUsage.lean:1609, 1660-1661), after \
    it snapshots the recorded reads (ReadSnapshot.take, :1556). Reading such a file back at elaboration is outside the \
    cutoff's guarantee, as `include_str` or reading an `.olean` directly is")]

def allowedNames : NameSet := allowed.foldl (fun s (n, _) => s.insert n) {}

/-- Public callers allowed in one module only (a name such as `main` that several shipped roots declare), with the
module and the reason. -/
def allowedIn : List (Name × Name × String) := [
  (`main, `LeanIR, "the leanir executable's entry point: it writes the IR of the module it compiles to .ir files \
    (mkIRData, saveModuleDataParts, LeanIR.lean:73, 171-174) and returns an exit code; no module imports LeanIR")]

def valueOf? : ConstantInfo → Option Expr
  | .defnInfo v => some v.value
  | .opaqueInfo v => some v.value
  | _ => none

def modOf (env : Environment) (n : Name) : Name :=
  match env.getModuleIdxFor? n with
  | some i => env.header.moduleNames[i.toNat]!
  | none => env.mainModule

/-- The sealed types: a native whose type mentions one can read under the seal. -/
def sealedTypes : List Name := [`Lean.SealedData, `Lean.SealedDataImpl, `Lean.ImportedConsts, `Lean.ModuleData,
  `Lean.EnvironmentHeader]

def mentionsSealedType (e : Expr) : Bool :=
  e.getUsedConstants.any fun c => sealedTypes.contains ((privateToUserName? c).getD c)

/-- Whether `n` is a native: an `@[extern]` declaration or one with an `@[implemented_by]` target. -/
def isNative (env : Environment) (n : Name) : Bool :=
  (getExternAttrData? env n).isSome || (Compiler.getImplementedBy? env n).isSome

/--
The private declarations that read import data without a record although no `SealedData` is in their type or value:
the raw accessors of extension state, which the usage machinery and the precise readers documented at each call
(Environment.lean) call. V2 requires a record for every read code makes of an import, so each is a reader. Each is
`(module, name)` with the reason, at the commit that last changed this list.
-/
def unrecordedSeeds : List (Name × Name × String) := [
  (`Lean.Environment, `Lean.EnvExtension.getStateRaw,
    "an extension's state, imported data included, with no noteUsageState, Environment.lean:2061-2063"),
  (`Lean.Environment, `Lean.EnvExtension.getStateRawUnsafe, "getStateRaw's implementation, Environment.lean:1997"),
  (`Lean.Environment, `Lean.PersistentEnvExtension.getStateRaw,
    "a persistent extension's state with no recordStateRead, Environment.lean:2451-2455"),
  (`Lean.Environment, `Lean.PersistentEnvExtension.getModuleEntriesRaw,
    "an imported module's entries (importedEntriesRaw), Environment.lean:2357-2363"),
  (`Lean.Environment, `Lean.PersistentEnvExtension.getModuleIREntriesRaw,
    "an imported module's IR entries, Environment.lean:2372"),
  (`Lean.Environment, `Lean.Environment.getImportedKernelDuplicatesRaw,
    "the imported kernel constants several modules declare, Environment.lean:2168"),
  (`Lean.Environment, `Lean.PersistentEnvExtension.exportedEntriesRaw,
    "a persistent extension's exported entries with no record, Environment.lean:2702"),
  (`Lean.ScopedEnvExtension, `Lean.ScopedEnvExtension.getStateRaw,
    "a scoped extension's state with no record, ScopedEnvExtension.lean:310"),
  (`Lean.Environment, `Lean.Environment.const2ModIdxCacheRef,
    "the cached module map of the imported constants, read with no noteAllResolved, Environment.lean:1105-1106"),
  -- the raw state primitives: each hands an extension's state, imported data included, to its caller or to a callback
  (`Lean.Environment, `Lean.EnvExtension.getStateImpl, "an extension's state, read with no record, Environment.lean:1860"),
  (`Lean.Environment, `Lean.EnvExtension.modifyStateImpl,
    "hands an extension's state to a callback, with no record, Environment.lean:1849-1854"),
  (`Lean.Environment, `Lean.EnvExtension.modifyStateCore,
    "hands an extension's state to a callback, with no record, Environment.lean:1905"),
  (`Lean.Environment, `Lean.EnvExtension.modifyStateRaw,
    "hands an extension's state to a callback, with no record, Environment.lean:1953-1965"),
  (`Lean.Environment, `Lean.PersistentEnvExtension.modifyStateRaw,
    "hands a persistent extension's state to a callback, with no record, Environment.lean:2481-2485"),
  -- the switches of recording itself: each changes what later reads record, or drops what was recorded
  (`Lean.Environment, `Lean.registerUsageExtensionNative,
    "overwrites an extension's recording policy, after which its state reads record nothing, Environment.lean:2555, \
    usage_digest.cpp:1396-1404"),
  (`Lean.Util.ModuleUsage, `Lean.ModuleUsage.registerDigestedTables,
    "marks extensions digested, after which their declaration reads record the declaration alone, \
    ModuleUsage.lean:69, usage_digest.cpp:1387-1393, 1433-1434"),
  (`Lean.Util.UsedByChecks, `Lean.usageRecordingRef,
    "switches recording of used names, specialization keys and declaration constants, UsedByChecks.lean:27"),
  (`Lean.Util.UsedByChecks, `Lean.usedByChecksRef,
    "the names the interpreter resolved and the declarations added, UsedByChecks.lean:30"),
  (`Lean.Util.UsedByChecks, `Lean.specLookupsRef, "the specialization-cache keys looked up, UsedByChecks.lean:34"),
  (`Lean.Util.UsedByChecks, `Lean.compilerCodeRef,
    "whether the compile ran code its used names do not cover, UsedByChecks.lean:246"),
  (`Lean.Util.UsedByChecks, `Lean.pluginLoadingRef, "whether a plugin's initializers are running, UsedByChecks.lean:265"),
  (`Lean.Util.UsedByChecks, `Lean.compileHintsRef,
    "the unification hints that matched inside a compile, UsedByChecks.lean:288"),
  (`Lean.Util.UsedByChecks, `Lean.declConstsRef, "the constants of each declaration added, UsedByChecks.lean:309"),
  (`Lean.ExtraModUses, `Lean.extraModUsesByChecksRef,
    "the extra module uses this process recorded, which the usage writer writes, ExtraModUses.lean:99-102")]

/-- The type heads of extension and reference declarations: their state can hold import data (check 5). -/
def stateTypes : List Name := [`Lean.EnvExtension, `Lean.PersistentEnvExtension, `Lean.SimplePersistentEnvExtension,
  `Lean.ScopedEnvExtension, `Lean.SimpleScopedEnvExtension, `Lean.TagDeclarationExtension,
  `Lean.MapDeclarationExtension, `Lean.TagAttribute, `Lean.ParametricAttribute, `Lean.EnumAttributes,
  `Lean.KeyedDeclsAttribute, `IO.Ref, `ST.Ref, `IO.Mutex, `Std.Mutex, `Lean.EnvExtensionInterfaceUnsafe.Ext]

/-- The raw primitives the walk of the IR call graph starts from, besides the unsealing cast and the private natives over
sealed types: the casts of an extension's stored state (every unrecorded state read or state-handing write reaches one),
the cached module map, and the switches of recording itself. Each is
`@[extern]`, `@[noinline]`, or an initialized constant (an `IO.Ref`), so that every caller's IR names it (check 7). The
raw readers of `unrecordedSeeds` are each required to reach one. -/
def primitives : List (Name × Name) := [
  (`Lean.Environment, `Lean.EnvExtension.getStateImpl), (`Lean.Environment, `Lean.EnvExtension.modifyStateImpl),
  (`Lean.Environment, `Lean.Environment.const2ModIdxCacheRef),
  (`Lean.Environment, `Lean.registerUsageExtensionNative), (`Lean.Util.ModuleUsage, `Lean.ModuleUsage.registerDigestedTables),
  (`Lean.Util.UsedByChecks, `Lean.usageRecordingRef), (`Lean.Util.UsedByChecks, `Lean.usedByChecksRef),
  (`Lean.Util.UsedByChecks, `Lean.specLookupsRef), (`Lean.Util.UsedByChecks, `Lean.compilerCodeRef),
  (`Lean.Util.UsedByChecks, `Lean.pluginLoadingRef), (`Lean.Util.UsedByChecks, `Lean.compileHintsRef),
  (`Lean.Util.UsedByChecks, `Lean.declConstsRef), (`Lean.ExtraModUses, `Lean.extraModUsesByChecksRef)]

/-- The private extension and reference declarations of the sealed modules whose state is not a reader's, each with
why reading it gives no import data without a record (check 5). -/
def stateExplained : List (Name × Name × String) := [
  (`Lean.Compiler.LCNF.PhaseExt, `Lean.Compiler.LCNF.baseTransparentDeclsExt, "a plain EnvExtension of the module's \
    own declarations (mkOrderedDeclSetExt), read with getState, which records, PhaseExt.lean:28"),
  (`Lean.Compiler.LCNF.PhaseExt, `Lean.Compiler.LCNF.monoTransparentDeclsExt, "a plain EnvExtension of the module's \
    own declarations (mkOrderedDeclSetExt), read with getState, which records, PhaseExt.lean:32"),
  (`Lean.Compiler.LCNF.PhaseExt, `Lean.Compiler.LCNF.impureTransparentDeclsExt, "a plain EnvExtension of the \
    module's own declarations (mkOrderedDeclSetExt), read with getState, which records, PhaseExt.lean:36"),
  (`Lean.Compiler.LCNF.PhaseExt, `Lean.Compiler.LCNF.getTransparencyExt, "selects one of the three extensions above, \
    PhaseExt.lean:38-41"),
  (`Lean.Compiler.LCNF.Specialize, `Lean.Compiler.LCNF.Specialize.specCacheExt, "an extension: code reads it through \
    the extension API, whose accessors record (EnvExtension.getState, Environment.lean:2066-2069; \
    PersistentEnvExtension.getState, :2462-2465; getModuleEntries, :2384-2387); its raw accessors are members of S"),
  (`Lean.Compiler.MetaAttr, `Lean.declMetaExt, "an extension: code reads it through the extension API, whose \
    accessors record (EnvExtension.getState, Environment.lean:2066-2069; PersistentEnvExtension.getState, \
    :2462-2465; getModuleEntries, :2384-2387); its raw accessors are members of S"),
  (`Lean.Compiler.MetaAttr, `Lean.metaExt, "an extension: code reads it through the extension API, whose accessors \
    record (EnvExtension.getState, Environment.lean:2066-2069; PersistentEnvExtension.getState, :2462-2465; \
    getModuleEntries, :2384-2387); its raw accessors are members of S"),
  (`Lean.Environment, `Lean.kernelDeclarersExt, "an extension: code reads it through the extension API, whose \
    accessors record (EnvExtension.getState, Environment.lean:2066-2069; PersistentEnvExtension.getState, \
    :2462-2465; getModuleEntries, :2384-2387); its raw accessors are members of S"),
  (`Lean.ExtraModUses, `Lean.extraModUses, "an extension: code reads it through the extension API, whose accessors \
    record (EnvExtension.getState, Environment.lean:2066-2069; PersistentEnvExtension.getState, :2462-2465; \
    getModuleEntries, :2384-2387); its raw accessors are members of S"),
  (`Lean.ExtraModUses, `Lean.isExtraRevModUseExt, "an extension: code reads it through the extension API, whose \
    accessors record (EnvExtension.getState, Environment.lean:2066-2069; PersistentEnvExtension.getState, \
    :2462-2465; getModuleEntries, :2384-2387); its raw accessors are members of S"),
  (`Lean.Namespace, `Lean.namespacesExt, "an extension: code reads it through the extension API, whose accessors \
    record (EnvExtension.getState, Environment.lean:2066-2069; PersistentEnvExtension.getState, :2462-2465; \
    getModuleEntries, :2384-2387); its raw accessors are members of S"),
  (`Lean.Structure, `Lean.structureExt, "an extension: code reads it through the extension API, whose accessors \
    record (EnvExtension.getState, Environment.lean:2066-2069; PersistentEnvExtension.getState, :2462-2465; \
    getModuleEntries, :2384-2387); its raw accessors are members of S"),
  (`Lean.Util.CollectAxioms, `Lean.exportedAxiomsExt, "an extension: code reads it through the extension API, whose \
    accessors record (EnvExtension.getState, Environment.lean:2066-2069; PersistentEnvExtension.getState, \
    :2462-2465; getModuleEntries, :2384-2387); its raw accessors are members of S"),
  (`Lean.Util.ModuleUsage, `Lean.ModuleUsage.ext, "an extension: code reads it through the extension API, whose \
    accessors record (EnvExtension.getState, Environment.lean:2066-2069; PersistentEnvExtension.getState, \
    :2462-2465; getModuleEntries, :2384-2387); its raw accessors are members of S; a read of the usage writer's own \
    tables is marked unvouched (Environment.lean:1734-1736)"),
  (`Lean.Util.ModuleUsage, `Lean.ModuleUsage.extDigestsExt, "an extension: code reads it through the extension API, \
    whose accessors record (EnvExtension.getState, Environment.lean:2066-2069; PersistentEnvExtension.getState, \
    :2462-2465; getModuleEntries, :2384-2387); its raw accessors are members of S; a read of the usage writer's own \
    tables is marked unvouched (Environment.lean:1734-1736)"),
  (`Lean.Util.ModuleUsage, `Lean.ModuleUsage.providesExt, "an extension: code reads it through the extension API, \
    whose accessors record (EnvExtension.getState, Environment.lean:2066-2069; PersistentEnvExtension.getState, \
    :2462-2465; getModuleEntries, :2384-2387); its raw accessors are members of S; a read of the usage writer's own \
    tables is marked unvouched (Environment.lean:1734-1736)"),
  (`Lean.Util.ModuleUsage, `Lean.ModuleUsage.tableExt, "an extension: code reads it through the extension API, whose \
    accessors record (EnvExtension.getState, Environment.lean:2066-2069; PersistentEnvExtension.getState, \
    :2462-2465; getModuleEntries, :2384-2387); its raw accessors are members of S; a read of the usage writer's own \
    tables is marked unvouched (Environment.lean:1734-1736)"),
  (`Lean.Environment, `Lean.EnvExtension.mk, "the constructor of an extension, which holds no state of its own (the \
    state lives in the environment)"),
  (`Lean.Environment, `Lean.EnvExtension.mk._flat_ctor, "the constructor of an extension, which holds no state of \
    its own (the state lives in the environment)"),
  (`Lean.Environment, `Lean.registerEnvExtension.unsafe_4, "registerEnvExtension's implementation: it builds an \
    extension at initialization"),
  (`Lean.Environment, `Lean.registerEnvExtension.unsafe_impl_5, "registerEnvExtension's implementation: it builds an \
    extension at initialization"),
  (`Lean.Environment, `Lean.EnvExtension.envExtensionsRef, "the extensions registered at initialization: no module's \
    data, Environment.lean:1812"),
  (`Lean.Environment, `Lean.EnvExtension.numTrackedExtsRef, "the number of generation-tracked extensions registered \
    at initialization, Environment.lean:1813"),
  (`Lean.Environment, `Lean.importReadMetadataRef, "each registered extension's read policy, set at registration: no \
    module's data, Environment.lean:1758-1763"),
  (`Lean.Environment, `Lean.RealizationContext.realizeMapRef, "the realizations this process computed: empty when \
    made (Environment.lean:1174, 3439), filled only by realizeValue's callback (:3660-3700), whose reads of imports \
    are recorded as it runs")]

/-- The cast out of `SealedData`, the raw unsealing primitive, and the cast in, which seals and reads nothing: the only
declarations whose code may cast to or from the representation (check 7). Both are `@[noinline]`, so that the emitted IR
of every other declaration names them. -/
def unsealCast : Name := mkPrivateNameCore `Lean.ConstTrie `Lean.SealedData.getUnsafe
def sealCast : Name := mkPrivateNameCore `Lean.ConstTrie `Lean.SealedData.mkUnsafe

/-- The name the emitted IR uses for a call of `n`: its `@[implemented_by]` target, if it has one. -/
def irName (env : Environment) (n : Name) : Name := (Compiler.getImplementedBy? env n).getD n

/-- The seeds of S: the unsealing cast, the raw primitives (`primitives`), and every private `@[extern]` declaration whose
type mentions a sealed type (C code, which the IR does not show, reads under the seal). -/
def seedsOf (env : Environment) : NameSet :=
  let s : NameSet := if env.contains unsealCast then ({} : NameSet).insert unsealCast else {}
  let s := primitives.foldl (init := s) fun s (m, u) =>
    let n := mkPrivateNameCore m u
    if env.contains n then s.insert n else s
  env.constants.fold (init := s) fun s n ci =>
    if isPrivateName n && (getExternAttrData? env n).isSome && mentionsSealedType ci.type then s.insert n else s

/-- Every IR declaration of the loaded modules (the `.ir` and the `.olean` parts) and of the main module, by name. -/
def irDeclMap (env : Environment) : Std.HashMap Name IR.Decl := Id.run do
  let mut m : Std.HashMap Name IR.Decl := {}
  for i in [0:env.header.moduleNames.size] do
    for d in IR.declMapExt.getModuleIREntries env i ++ IR.declMapExt.getModuleEntries env i do
      m := m.insert d.name d
  for (n, d) in (IR.declMapExt.getState env).toList do
    m := m.insert n d
  return m

/-- The names an IR declaration `d` derives from, if `d` is no constant: each strict prefix of its name (an auxiliary
of that declaration, such as `_redArg`, `_lambda_1`, `_closed_1` or `_boxed`), and each name that continues after an
`_at_` component (a specialization made in that declaration). Such a declaration is code of the one it derives from,
callable by its IR name or its C symbol. -/
def derivedBases (d : Name) : Array Name := Id.run do
  let mut acc := #[]
  let mut p := d.getPrefix
  while !p.isAnonymous do
    acc := acc.push p
    p := p.getPrefix
  unless d.components.any (· == `_at_) do return acc
  let comps := d.components.toArray
  let ofComps (lo hi : Nat) : Name := (comps.extract lo hi).foldl (· ++ ·) .anonymous
  for j in [0:comps.size] do
    if comps[j]! == `_at_ then
      for k in [j+2:comps.size+1] do
        acc := acc.push (ofComps (j+1) k)
  return acc

/-- What the walk of the IR call graph found: S, the public constants it reached that are not allowed (check 2), and the
allowed declarations whose IR names a member of S (check 6). -/
structure Reach where
  s : NameSet := {}
  leaks : NameSet := {}
  boundary : NameSet := {}
  irDecls : Nat := 0

/--
S, from what code does: the seeds, and every declaration whose emitted IR reaches one, computed backwards over the
whole IR call graph of the loaded modules. A declaration reaches `x` when its IR names `x` (a call, or a partial
application that builds a closure), when `x` is its `@[implemented_by]` target, or when it is an IR declaration derived
from `x` (`derivedBases`). The walk stops at the allowed declarations (`allowedNames`, `allowedIn` and `extra`, each with
its IR name), the recording readers: they join no set, and their own IR is checked instead (check 6). A public constant
it reaches that is not allowed is a finding of check 2 and joins no set either. Constructors, projections that return a
sealed value, `noConfusion`, `inj`, `sizeOf_spec` and `_default` stay out because their code reaches no seed.
-/
def reach (env : Environment) (seeds : NameSet) (extra : NameSet := {}) : Reach := Id.run do
  let decls := irDeclMap env
  -- `callers`: for each name, the declarations that reach it directly. Each name gets an index into `adj`, whose arrays
  -- are extended in place (`Array.modify` takes the element out first, so it is unshared); a sort of the edges by
  -- name would be quadratic in the many edges into common callees (`Array.qsort` puts equal keys on one side)
  let mut index : Std.HashMap Name Nat := {}
  let mut adj : Array (Array Name) := #[]
  let mut edges : Array (Name × Name) := #[]
  for (n, d) in decls do
    for c in IR.collectUsedDecls env [d] do
      unless c == n do edges := edges.push (c, n)
    unless env.contains n do
      for b in derivedBases n do edges := edges.push (b, n)
  edges := env.constants.fold (init := edges) fun es n _ =>
    match Compiler.getImplementedBy? env n with
    | some t => es.push (t, n)
    | none => es
  for (x, y) in edges do
    match index[x]? with
    | some i => adj := adj.modify i (·.push y)
    | none =>
      index := index.insert x adj.size
      adj := adj.push #[y]
  let callers (x : Name) : Array Name := match index[x]? with
    | some i => adj[i]!
    | none => #[]
  let mut allowedIR : NameSet := {}
  for n in extra do allowedIR := (allowedIR.insert n).insert (irName env n)
  for n in allowedNames do allowedIR := (allowedIR.insert n).insert (irName env n)
  for (n, m, _) in allowedIn do
    if env.contains n && modOf env n == m then allowedIR := (allowedIR.insert n).insert (irName env n)
  let mut r : Reach := { s := seeds, irDecls := decls.size }
  let mut work : Array Name := #[]
  for x in seeds do work := work.push x
  while !work.isEmpty do
    let x := work.back!
    work := work.pop
    for y in callers x do
      if r.s.contains y then continue
      if allowedIR.contains y then
        r := { r with boundary := r.boundary.insert y }
        continue
      if env.contains y && !isPrivateName y then
        r := { r with leaks := r.leaks.insert y }
        continue
      r := { r with s := r.s.insert y }
      work := work.push y
  return r

/-- The type-based set, kept as a cross-check of S: the private declarations whose type or value mentions `SealedData`
(or its implementation), and the private natives whose type mentions a sealed type. -/
def byType (env : Environment) : NameSet :=
  let seed (c : Name) := let u := (privateToUserName? c).getD c
    u == `Lean.SealedData || u == `Lean.SealedDataImpl
  env.constants.fold (init := {}) fun s n ci =>
    if isPrivateName n && (ci.type.getUsedConstants.any seed || (valueOf? ci).any (·.getUsedConstants.any seed) ||
        (isNative env n && mentionsSealedType ci.type)) then s.insert n else s

/-- Check 6: the allowed declarations whose IR names a member of S (`Reach.boundary`) that a compile, the toolchain's
or a workspace's, could copy into other code: one the inliner may inline (an inline attribute other than `noinline`,
or none, which lets it inline a small body) or one the specializer would specialize (a stored `SpecEntry`, which the
specializer of any compile reads). Each with what fails. -/
def check6 (env : Environment) (boundary : NameSet) : Array String := Id.run do
  let mut acc := #[]
  for b in boundary do
    let extern := (getExternAttrData? env b).isSome
    let inl := !extern && Compiler.getInlineAttribute? env b != some .noinline
    let spec := (Compiler.LCNF.getSpecEntryCore? env b).isSome
    if inl || spec then
      acc := acc.push s!"{b} ({modOf env b}):{if inl then " inlinable" else ""}{if spec then " specializable" else ""}"
  return acc

/-- Check 7 (the primitives' bodies appear in no other IR): the seeds whose IR name is neither `@[extern]` nor
`@[noinline]`, and the unsafe declarations other than the two casts whose value casts (`unsafeCast`) to or from
`SealedData` or its representation. -/
def check7 (env : Environment) (seeds : NameSet) : Array String := Id.run do
  let sealTy (e : Expr) : Bool := e.getUsedConstants.any fun c =>
    let u := (privateToUserName? c).getD c
    u == `Lean.SealedData || u == `Lean.SealedDataImpl
  let mut acc := #[]
  for s in seeds do
    let t := irName env s
    unless (getExternAttrData? env t).isSome || Compiler.getInlineAttribute? env t == some .noinline ||
        (getInitFnNameFor? env t).isSome || (getBuiltinInitFnNameFor? env t).isSome do
      acc := acc.push s!"seed {s} ({modOf env s}): its IR name {t} is neither extern nor noinline"
  acc := env.constants.fold (init := acc) fun acc n ci =>
    if !ci.isUnsafe || n == unsealCast || n == sealCast then acc
    else match valueOf? ci with
      | some v =>
        if (v.find? fun e => e.isAppOfArity ``unsafeCast 3 && (sealTy e.getAppArgs[0]! || sealTy e.getAppArgs[1]!)).isSome
        then acc.push s!"cast {n} ({modOf env n}): casts to or from the representation of SealedData"
        else acc
      | none => acc
  return acc

/-- Check 1: the members of `s` that lie outside the modules of `list`, with their modules. -/
def check1 (env : Environment) (s : NameSet) (list : Array Name) : Array (Name × Name) := Id.run do
  let mut acc := #[]
  for n in s do
    unless env.contains n do continue
    let m := modOf env n
    unless list.contains m do acc := acc.push (n, m)
  return acc

def isAllowed (env : Environment) (n : Name) : Bool :=
  allowedNames.contains n || allowedIn.any (fun (a, am, _) => a == n && am == modOf env n)

/-- Check 2: the public constants the walk of the IR call graph reached that are not allowed (`Reach.leaks`). -/
def check2 (env : Environment) (r : Reach) : Array (Name × Name) := Id.run do
  let mut acc := #[]
  for n in r.leaks do acc := acc.push (n, modOf env n)
  return acc

/-- Check 3: the `import all` edges `(m, t)` into the list from a module outside it. -/
def check3 (edges : Array (String × String)) (list : Array Name) : Array String :=
  let names := list.map toString
  edges.filterMap fun (m, t) => if names.contains t && !names.contains m then some s!"{m} (import all {t})" else none

/-- Check 4: the public natives whose type mentions a sealed type and that are not allowed. -/
def check4 (env : Environment) : Array (Name × Name) :=
  env.constants.fold (init := #[]) fun acc n ci =>
    if isPrivateName n || isAllowed env n then acc
    else if isNative env n && mentionsSealedType ci.type then acc.push (n, modOf env n)
    else acc

def fmt (xs : Array (Name × Name)) : Array String := xs.map fun (n, m) => s!"{n} ({m})"

/-- The C symbols through which compiled code reaches `n`: its symbol stem and boxed stem, its export name, and its
extern symbols (an inline extern pattern is kept whole). -/
def symbolsOf (env : Environment) (n : Name) : Array String := Id.run do
  let stem := getSymbolStem env n
  let mut syms := #[stem, mkMangledBoxedName stem]
  if let some e := getExportNameFor? env n then syms := syms.push e.toString
  if let some d := getExternAttrData? env n then
    for entry in d.entries do
      match entry with
      | .standard _ f => syms := syms.push f
      | .inline _ pat => syms := syms.push pat
      | _ => pure ()
  return syms

/-- `n`'s components joined by dots, unescaped: how `Lean.sealedDataReaders` spells a name (`Lean.nameOfDotted`). -/
def dotted (n : Name) : String :=
  ".".intercalate (n.components.map fun
    | .str _ s => s
    | .num _ k => toString k
    | .anonymous => "")

/-- Check 5's inventory: the private extension and reference declarations of the modules `mods`, each as
`module name type-head full-name` (the full name dotted). -/
def stateInventory (env : Environment) (mods : Array Name) : Array String :=
  env.constants.fold (init := #[]) fun acc n ci =>
    if isPrivateName n && mods.contains (modOf env n) then
      match ci.type.getForallBody.getAppFn.constName? with
      | some h =>
        if stateTypes.contains h then acc.push s!"{modOf env n} {(privateToUserName? n).getD n} {h} {dotted n}" else acc
      | none => acc
    else acc

/-- The census lines of the environment `env`: one per finding of checks 1, 2 and 4 (and of check 1 without
`Lean.Util.ModuleUsage` in the list), one per loaded module and one per `import all` edge of a loaded module's header. -/
def report (env : Environment) : IO Unit := do
  let seeds := seedsOf env
  let r := reach env seeds
  let s := r.s
  for x in fmt (check1 env s sealedDataModules) do IO.println s!"C1 {x}"
  for x in fmt (check1 env s (sealedDataModules.filter (· != `Lean.Util.ModuleUsage))) do IO.println s!"C1W {x}"
  for x in fmt (check2 env r) do IO.println s!"C2 {x}"
  for x in fmt (check4 env) do IO.println s!"C4 {x}"
  for x in check6 env r.boundary do IO.println s!"C6 {x}"
  for x in check7 env seeds do IO.println s!"C7 {x}"
  for n in s do
    unless env.contains n && modOf env n == env.mainModule do
      IO.println s!"S {dotted n}"
      unless nameOfDotted (dotted n) == n do IO.println s!"RT {dotted n}"
      for sym in symbolsOf env n do IO.println s!"SYM {sym}"
  IO.println s!"IRDECLS {r.irDecls}"
  for (m, u, _) in unrecordedSeeds do
    let n := mkPrivateNameCore m u
    if env.contains n && !s.contains n then IO.println s!"UNREACHED {m} {u}"
  for (m, u) in primitives do
    if env.contains (mkPrivateNameCore m u) then IO.println s!"PRIM {m} {u}"
  -- the cross-check: each declaration the type-based scan names that S leaves out, with why its code reaches no seed
  let decls := irDeclMap env
  for n in byType env do
    unless s.contains n || modOf env n == env.mainModule do
      let why := if decls.contains (irName env n) then "its IR names no member of S" else "it has no IR (no code)"
      IO.println s!"XS {dotted n}: {why}"
  for (m, u, _) in unrecordedSeeds do
    if env.contains (mkPrivateNameCore m u) then IO.println s!"SEED {m} {u}"
  for x in stateInventory env sealedDataModules do IO.println s!"STATE {x}"
  let mds := env.header.moduleData
  for i in [0:env.header.moduleNames.size] do
    let m := env.header.moduleNames[i]!
    IO.println s!"LOADED {m}"
    let some md := mds[i]? | continue
    for imp in md.imports do
      if imp.importAll then IO.println s!"EDGE {m} {imp.module}"
-- census:shared:end

/-- The roots the toolchain is known to ship; the census fails if one of them is missing from `lib/lean`. -/
def expectedRoots : Array Name :=
  #[`Init, `Lake, `LakeMain, `Lean, `LeanChecker, `LeanExport, `LeanIR, `Leanc, `Std]

/-- Every module of the toolchain's `lib/lean`, from its `.olean` files. -/
def shippedModules : IO (Array Name) := do
  let libDir ← getLibDir (← findSysroot)
  let n := libDir.components.length
  let mut mods := #[]
  for f in ← libDir.walkDir do
    unless f.extension == some "olean" do continue
    let comps := f.components.drop n
    let some stem := (System.FilePath.mk comps.getLast!).fileStem | continue
    mods := mods.push ((comps.dropLast ++ [stem]).foldl Name.mkStr .anonymous)
  return mods

def dedup (xs : Array String) : Array String :=
  (xs.foldl (fun (s : Std.HashSet String) x => s.insert x) {}).toArray.qsort (· < ·)

/-- The lines of `report` for an environment that imports `mods` (with `Lean` and `Std`, for the census code), from a
`lean` process of its own: an import frees its compacted regions at the end, while process-global lookup caches may
still point into them, so the scans do not share a process. -/
def scanIn (lean : String) (dir : System.FilePath) (shared : String) (tag : String) (mods : Array Name) :
    IO (Array String) := do
  let imports := (#[`Lean, `Std] ++ mods).foldl (fun (a : Array Name) m => if a.contains m then a else a.push m) #[]
  let file := dir / s!"Census{tag}.lean"
  IO.FS.writeFile file <| String.join (imports.toList.map (s!"import {·}\n")) ++
    "open Lean Elab Command\n" ++ shared ++ "\nrun_cmd do report (← getEnv)\n"
  let out ← IO.Process.output { cmd := lean, args := #[file.toString] }
  unless out.exitCode == 0 do
    throw <| IO.userError s!"census: the scan of {mods} failed (exit {out.exitCode}):\n{out.stdout}\n{out.stderr}"
  return (out.stdout.splitOn "\n").toArray

/-- What the scan of the shipped modules found. -/
structure Scan where
  roots : Array String := #[]
  allScanned : Bool := false
  lines : Array String := #[]

def Scan.get (o : Scan) (tag : String) : Array String :=
  dedup <| o.lines.filterMap fun l => if l.startsWith (tag ++ " ") then some (l.drop (tag.length + 1)).toString else none

/-- Scans each root of the toolchain, then each module no root reaches, in a `lean` process of its own. -/
def scan (shared : String) : IO Scan := do
  let mods ← shippedModules
  if mods.isEmpty then throw <| IO.userError "census: no module found in the toolchain's lib/lean"
  let roots := (mods.filter (·.isAtomic)).qsort (toString · < toString ·)
  for r in expectedRoots do
    unless roots.contains r do throw <| IO.userError s!"census: the toolchain's lib/lean has no root {r}"
  let lean := (← IO.appPath).toString
  let dir : System.FilePath := "sealedDataCensus.tmp"
  if ← dir.pathExists then IO.FS.removeDirAll dir
  IO.FS.createDirAll dir
  let mut lines := #[]
  for r in roots do
    lines := lines ++ (← scanIn lean dir shared (toString r) #[r])
  let loaded (ls : Array String) : Std.HashSet String :=
    ls.foldl (fun s l => if l.startsWith "LOADED " then s.insert (l.drop 7).toString else s) {}
  let mut seen := loaded lines
  let mut i := 0
  for m in mods do
    unless seen.contains (toString m) do
      i := i + 1
      let ls ← scanIn lean dir shared s!"Unreached{i}" #[m]
      lines := lines ++ ls
      seen := loaded lines
  IO.FS.removeDirAll dir
  return { roots := roots.map toString, allScanned := mods.all (seen.contains <| toString ·), lines }

run_cmd do
  let src ← IO.FS.readFile (← getFileName)
  -- the markers, built so that this code does not contain them
  let (beginMark, endMark) := ("-- census:" ++ "shared:begin", "-- census:" ++ "shared:end")
  let parts := src.splitOn beginMark
  unless parts.length == 2 do throwError "census: {← getFileName} needs one shared part"
  let some shared := ((parts[1]!).splitOn endMark).head? | throwError "census: the shared part has no end"
  -- the rest of the begin marker's line is a comment of this file, not code
  let shared := "\n".intercalate ((shared.splitOn "\n").drop 1)
  let o ← scan shared
  IO.println s!"toolchain roots: {o.roots.toList}"
  IO.println s!"every shipped module scanned: {o.allScanned}"
  let edges := (o.get "EDGE").filterMap fun l => match l.splitOn " " with
    | [m, t] => some (m, t)
    | _ => none
  IO.println s!"import all edges scanned: {decide (edges.size > 0)}"
  -- the planted failures are in this file, so checks 1, 2 and 4 also run on this file's environment
  let env ← getEnv
  let seeds := seedsOf env
  let plantedReaders : NameSet := (({} : NameSet).insert `plantedInlineReader).insert `plantedSpecReader
    |>.insert `plantedGoodReader
  let r := reach env seeds plantedReaders
  let s := r.s
  let here := check1 env s sealedDataModules
  let isPlanted (u : Name) (n : Name) := n == u || privateToUserName? n == some u
  let planted1 := here.any fun (n, m) => m == env.mainModule && isPlanted `plantedRaw n
  let planted1n := here.any fun (n, m) => m == env.mainModule && isPlanted `plantedPrivateNative n
  IO.println s!"check 1 (the list is complete): planted plantedRaw reported: {planted1}; planted native \
    plantedPrivateNative reported: {planted1n}; other modules: {(o.get "C1").toList}"
  IO.println s!"check 1 without Lean.Util.ModuleUsage in the list: reports Lean.Util.ModuleUsage: \
    {(o.get "C1W").any (·.endsWith "(Lean.Util.ModuleUsage)")}"
  let v2 := check2 env r
  IO.println s!"check 2 (public callers are allowed readers): planted plantedPublic reported: \
    {v2.any (·.1 == `plantedPublic)}; planted implemented_by plantedOpaque reported: {v2.any (·.1 == `plantedOpaque)}; \
    others: {(o.get "C2").toList}"
  let planted3 := (check3 #[("Planted.Forwarder", "Lean.Environment")] sealedDataModules).size == 1
  IO.println s!"check 3 (the list is closed under import all): planted Planted.Forwarder reported: {planted3}; \
    others: {(dedup (check3 edges sealedDataModules)).toList}"
  let without3 := sealedDataModules.filter (· != `Lean.Attributes)
  IO.println s!"check 3 without Lean.Attributes in the list: reports Lean.Attributes: \
    {(check3 edges without3).any (·.startsWith "Lean.Attributes ")}"
  IO.println s!"check 4 (public natives over sealed types are allowed): planted plantedNative reported: \
    {(check4 env).any (·.1 == `plantedNative)}; others: {(o.get "C4").toList}"
  -- the IR rule's planted cases (LINUX-2693's architect, condition 4), each with its control
  let inS (n : Name) := s.contains n
  let priv (u : Name) := mkPrivateNameCore env.mainModule u
  let specVia := s.toList.any fun n =>
    !env.contains n && n.components.any (· == `_at_) && (derivedBases n).contains (priv `plantedSpec)
  IO.println s!"IR rule: constructor-shaped PlantedHeader.mk in S: {inS (priv `PlantedHeader.mk)}, control \
    {inS (priv `PlantedHeader.mkCtl)}; closure plantedClosure in S: {inS (priv `plantedClosure)}, control \
    {inS (priv `plantedClosureCtl)}; implemented_by plantedImplOnly in S: {inS (priv `plantedImplOnly)}, control \
    {inS (priv `plantedImplCtl)}; specialization plantedSpec in S: {inS (priv `plantedSpec)} (a specialization of it \
    in S: {specVia}), control {inS (priv `plantedSpecCtl)}; constructor PlantedBox.mk in S: {inS `PlantedBox.mk}, \
    projection PlantedBox.val in S: {inS `PlantedBox.val}"
  -- check 6: allowed readers that name S, as any compile would treat them
  let c6 := check6 env r.boundary
  let c6has (n w : String) := c6.any fun x => x.startsWith (n ++ " ") && (x.splitOn w).length > 1
  IO.println s!"check 6 (allowed readers naming S are neither inlinable nor specializable): planted plantedInlineReader \
    reported inlinable: {c6has "plantedInlineReader" " inlinable"}, specializable: \
    {c6has "plantedInlineReader" " specializable"}; planted plantedSpecReader reported specializable: \
    {c6has "plantedSpecReader" " specializable"}, inlinable: {c6has "plantedSpecReader" " inlinable"}; control \
    plantedGoodReader reported: {c6.any (·.startsWith "plantedGoodReader ")}; others: {(o.get "C6").toList}"
  -- check 7: the primitives' bodies appear in no other IR
  let c7 := check7 env (seeds.insert (priv `plantedInlineSeed))
  let reprOpaque := (env.find? (mkPrivateNameCore `Lean.ConstTrie `Lean.SealedDataImpl)).any fun
    | .opaqueInfo _ => true
    | _ => false
  IO.println s!"check 7 (no IR outside the primitives unseals): planted plantedCast reported: \
    {c7.any (·.startsWith s!"cast {priv `plantedCast} ")}; planted inlinable seed plantedInlineSeed reported: \
    {c7.any (·.startsWith s!"seed {priv `plantedInlineSeed} ")}; the representation is opaque (no field to project): \
    {reprOpaque}; others: {(o.get "C7").toList}"
  -- S equals the shipped readers, and its symbols the shipped symbols
  let computed := dedup (o.get "S")
  let shipped := dedup sealedDataReaders
  let plantedDotted := dotted (priv `PlantedHeader.mk)
  IO.println s!"a shipped set that misses a member fails the comparison (planted PlantedHeader.mk): \
    {((computed.push plantedDotted).filter (!shipped.contains ·)).contains plantedDotted}"
  IO.println s!"cross-check (declarations the type-based scan names that S leaves out, with why): {(o.get "XS").toList}"
  IO.println s!"IR declarations scanned in every scan: {(o.get "IRDECLS").all (·.toNat! > 0) && !(o.get "IRDECLS").isEmpty}; \
    findRaw?._redArg in S: {computed.contains "_private.Lean.ConstTrie.0.Lean.ImportedConsts.findRaw?._redArg"}; \
    names that do not read back: {(o.get "RT").toList}"
  IO.println s!"precise compiler tables are digested own tables: \
    {Compiler.LCNF.declDigestedCompilerTables.all (ModuleUsage.digestedOwnTables.contains ·)}"
  IO.println s!"readers (Lean.sealedDataReaders equals S): missing from the list: \
    {(computed.filter (!shipped.contains ·)).toList}; listed but not in S: {(shipped.filter (!computed.contains ·)).toList}"
  let syms := dedup (o.get "SYM")
  let shippedSyms := dedup sealedDataSymbols
  IO.println s!"symbols (Lean.sealedDataSymbols equals the symbols of S): missing from the list: \
    {(syms.filter (!shippedSyms.contains ·)).toList}; listed but not of S: {(shippedSyms.filter (!syms.contains ·)).toList}"
  let seeds := dedup (o.get "SEED")
  IO.println s!"unrecorded seeds found: \
    {(unrecordedSeeds.filter fun (m, u, _) => !seeds.contains s!"{m} {u}").map (fun (m, u, _) => s!"{m} {u}") |>.isEmpty}"
  let prims := dedup (o.get "PRIM")
  IO.println s!"primitives found: {(primitives.filter fun (m, u) => !prims.contains s!"{m} {u}").isEmpty}; raw readers \
    that reach no primitive: {(o.get "UNREACHED").toList}"
  IO.println s!"planted transitive helper plantedRawNat in S: \
    {s.toList.any (fun n => privateToUserName? n == some `plantedRawNat)}"
  -- check 5: private state of the sealed modules is a reader or explained
  let explained := stateExplained.map fun (m, u, _) => s!"{m} {u}"
  let unexplained := (o.get "STATE").filter fun x =>
    let key := " ".intercalate ((x.splitOn " ").take 2)
    !computed.contains ((x.splitOn " ").getLastD "") && !explained.contains key
  IO.println s!"check 5 (private state of the sealed modules is a reader or explained): planted plantedRef reported: \
    {(stateInventory env #[env.mainModule]).any (·.splitOn " " |>.any (·.endsWith "plantedRef"))}; \
    unexplained: {unexplained.toList}"
