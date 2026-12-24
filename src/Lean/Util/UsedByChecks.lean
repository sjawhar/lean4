/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Data.NameMap.Basic
public import Lean.Declaration
public import Init.System.IO
import Init.Meta.Defs
import Lean.Util.FoldConsts
public section
namespace Lean

-- The recorders below that are new in this fork take any `Type u`, so that a generic function that wraps a value of
-- its own type parameter in one keeps the universe parameters it has without them (`ImportedConsts.foldlM`'s `σ`).
universe u v

/-!
Process state the usage data reads (`runFrontend`, `ModuleUsage.writeTrace`). The references are private, and the
public functions only switch recording on, add to what is recorded, or read it, so code that a module runs while
it is elaborated cannot clear or switch off what its usage data will say.
-/

/-- Whether this process records usage: switched on by `runFrontend` when it will write an `.olean` and its question
trace or contribution record (`--qtrace`, `--qcontrib`), never off. Off in the language server, which writes neither. -/
private builtin_initialize usageRecordingRef : IO.Ref Bool ← IO.mkRef false
/-- Constants of every declaration given to `addDecl` in this process, including those elaborated in an
environment that is then discarded (`example`, `#eval`, `#guard`), and the names `recordUsedName` adds. -/
private builtin_initialize usedByChecksRef : IO.Ref NameSet ← IO.mkRef {}
/-- The keys looked up in the specialization cache while recording is on (`recordSpecLookup`), the latest first.
A `List`: the value of a persistent reference is never exclusive, so an `Array` push would copy every key recorded
before it. -/
private builtin_initialize specLookupsRef : IO.Ref (List Expr) ← IO.mkRef []

/-- Switches on the recording of resolved names (`noteResolved`), in `src/library/usage_digest.cpp`. -/
@[extern "lean_usage_enable_resolved"]
private opaque enableResolvedRecording : BaseIO Unit

/-- Switches usage recording on for the rest of the process. -/
def enableUsageRecording : BaseIO Unit := do
  usageRecordingRef.set true
  enableResolvedRecording

/-- Whether usage recording is on. -/
def usageRecordingEnabled : BaseIO Bool :=
  usageRecordingRef.get

@[extern "lean_usage_heap_enter_io"]
private def usageHeapEnterNative : BaseIO Unit := pure ()
@[extern "lean_usage_heap_leave_io"]
private def usageHeapLeaveNative : BaseIO Unit := pure ()
@[extern "lean_usage_keep"]
private def usageKeepNative {α : Type} (a : @& α) : BaseIO α := pure a

/-- Switches this thread's Lean allocations to the usage recorder's heap (`src/runtime/mimalloc.cpp`) until the matching
`usageHeapLeave`. -/
@[inline] def usageHeapEnter : BaseIO Unit := unless Internal.isStage0 () do usageHeapEnterNative
/-- Ends the matching `usageHeapEnter`. -/
@[inline] def usageHeapLeave : BaseIO Unit := unless Internal.isStage0 () do usageHeapLeaveNative
/-- What a recorder keeps of `a` (`usage_keep`, `src/library/usage_digest.cpp`): `a` itself when it is persistent or
already the recorder heap's, else a copy in the recorder heap, so that no reference keeps one of the compile's own
objects alive. -/
@[inline] def usageKeep {α : Type} (a : @& α) : BaseIO α :=
  if Internal.isStage0 () then pure a else usageKeepNative a

@[extern "lean_usage_heap_failure"]
private def usageHeapFailureNative : BaseIO UInt32 := pure 0
@[extern "lean_usage_heap_usable"]
private def usageHeapUsableNative : BaseIO Bool := pure true

/-- The error number of the recorder heap's failed reservation (`src/runtime/mimalloc.cpp`), 0 when it has its arena. -/
def usageHeapFailure : BaseIO UInt32 := if Internal.isStage0 () then pure 0 else usageHeapFailureNative
/-- Whether there is a recorder heap: its arena was reserved, or `LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST=1` (tests only)
made one in the compile's arenas. Without one, the frontend leaves usage recording off. -/
def usageHeapUsable : BaseIO Bool := if Internal.isStage0 () then pure true else usageHeapUsableNative

/--
Runs `record`, a recorder's update of the state that usage recording keeps, on what it may keep of `a` (`usageKeep`),
in the usage recorder's heap (`usageHeapEnter`) and without counting what it allocates in this thread's heartbeats
(`IO.getNumHeartbeats`), as the imported-constant lookup caches do (`src/library/const_cache.cpp`): a compile counts
heartbeats against `maxHeartbeats`, and recording must not change what it elaborates. Neither may it change which
blocks the compile's own objects get, which a cache or hash map keyed by an object's address turns into work and
heartbeats: so the record allocates in its own heap and keeps none of the compile's objects (LINUX-4034's
c-heartbeats). Not inlined, with the record's work in the function `record`: inlined, the compiler can hoist the pure
part of a record above the counter read and the heap switch, where its allocations count and land on the compile's
heap. Pass a closed `record`, which the compiler allocates once, and its data as `a`.
-/
@[noinline] def recordUncounted {α : Type} (record : α → BaseIO Unit) (a : @& α) : BaseIO Unit := do
  let heartbeats ← IO.getNumHeartbeats
  usageHeapEnter
  record (← usageKeep a)
  usageHeapLeave
  IO.setNumHeartbeats heartbeats

/--
Records `n` as used when recording is on: names that reach the current module's compiled code or elaboration
without occurring in any of its terms, namely a specialization the specialization cache returns (possibly another
module's), the replacement of a `@[csimp]` theorem, and every declaration the IR interpreter resolves (called from
`src/library/ir_interpreter.cpp`, possibly on several threads).
-/
@[export lean_usage_record_used]
def recordUsedName (n : Name) : BaseIO Unit := do
  if (← usageRecordingRef.get) then recordUncounted (fun n => usedByChecksRef.modify (·.insert n)) n

/-- The names recorded as used so far. -/
def usedNames : BaseIO NameSet :=
  usedByChecksRef.get

/--
Records a lookup of `key` in the specialization cache when recording is on: whether an imported module provides
the key, and which one, decides whether the module's compile reuses another module's specialization or makes its
own, so the module's question trace asks the key's `spec` question (`ModuleUsage.writeTrace`).
-/
def recordSpecLookup (key : Expr) : BaseIO Unit := do
  if (← usageRecordingRef.get) then recordUncounted (fun key => specLookupsRef.modify (key :: ·)) key

/-- The specialization-cache keys looked up so far (`recordSpecLookup`), in the order looked up. -/
def lookedUpSpecKeys : BaseIO (Array Expr) := do
  return (← specLookupsRef.get).toArray.reverse

/--
Returns `x`, recording `n` when usage recording is on as a name whose defining module was looked up
(`Environment.getModuleIdxFor?`, which wraps its answer in it), hits and misses alike. The names are kept in
`src/library/usage_digest.cpp`, where code can only add to them; the recording, which no result depends on, cannot be
optimized away.
-/
@[never_extract, extern "lean_usage_note_resolved"]
def noteResolved {α : Type} (n : @& Name) (x : α) : α := x

@[never_extract, extern "lean_usage_note_resolved_in"]
def noteResolvedInNative {α : Type u} {β : Type} (root : @& α) (n : @& Name) (x : β) : β := x

/-- `noteResolved` for a lookup of `n` in the imported-constants view `root`, `contains`'s: recorded with the selector
of the view it is (`noteConstViews`), `publicConst` for the public base's, `privateConst` for the private base's, and
as `noteResolved` (`provider`) when it is neither. -/
@[inline, never_extract]
def noteResolvedIn {α : Type u} {β : Type} (root : @& α) (n : @& Name) (x : β) : β :=
  if Internal.isStage0 () then x else noteResolvedInNative root n x

/-- Returns `x`, recording when usage recording is on that the defining module of every name was read at once
(`Environment.const2ModIdx`). -/
@[never_extract, extern "lean_usage_note_all_resolved"]
def noteAllResolved {α : Type} (x : α) : α := x

/-- The names recorded by `noteResolved` so far, in no particular order. -/
@[extern "lean_usage_resolved_names"]
opaque resolvedNames : BaseIO (Array Name)

/-- Whether `noteAllResolved` recorded a read. -/
@[extern "lean_usage_all_resolved"]
opaque allResolved : BaseIO Bool

/-! The constructs under elaboration (LINUX-4034): each command and term elaborator marks its syntax kind while it
runs, so that a whole read of the name map or of a module's header names the construct that made it
(`src/library/usage_digest.cpp`, `lean_usage_construct_enter`). The markers return their argument and allocate
nothing; not inlined, so that the code around them is the code it was. -/

@[never_extract, extern "lean_usage_construct_enter"]
def noteConstructEnterNative {α : Type u} (kind : @& Name) (key : @& Syntax) (x : α) : α := x

/-- Marks the start of the elaboration of `key`, of syntax kind `kind`, on this thread. -/
@[noinline, never_extract]
def noteConstructEnter {α : Type u} (kind : @& Name) (key : @& Syntax) (x : α) : α :=
  if Internal.isStage0 () then x else noteConstructEnterNative kind key x

@[never_extract, extern "lean_usage_construct_leave"]
def noteConstructLeaveNative {α : Type u} (key : @& Syntax) (x : α) : α := x

/-- Marks the end of the elaboration of `key`: drops its frame and any an exception left above it. -/
@[noinline, never_extract]
def noteConstructLeave {α : Type u} (key : @& Syntax) (x : α) : α :=
  if Internal.isStage0 () then x else noteConstructLeaveNative key x

@[never_extract, extern "lean_usage_construct_to"]
def noteConstructToNative {α : Type u} (key : @& Syntax) (x : α) : α := x

/-- Drops the frames an exception left above the frame of `key`, which stays: a handler of `key`'s elaborator runs
in its frame. -/
@[noinline, never_extract]
def noteConstructTo {α : Type u} (key : @& Syntax) (x : α) : α :=
  if Internal.isStage0 () then x else noteConstructToNative key x

@[never_extract, extern "lean_usage_construct_reset"]
def noteConstructResetNative {α : Type u} (x : α) : α := x

/-- Drops every frame of this thread: a top-level command starts with none. -/
@[noinline, never_extract]
def noteConstructReset {α : Type u} (x : α) : α :=
  if Internal.isStage0 () then x else noteConstructResetNative x

/-- The syntax kind a construct frame names: a node's kind, else anonymous (`Syntax.getKind` builds a name for an
atom, and a marker allocates nothing). -/
@[inline] def constructKind (stx : Syntax) : Name :=
  match stx with
  | .node _ k _ => k
  | _ => .anonymous

@[extern "lean_usage_resolved_all_constructs"]
private opaque resolvedAllConstructsNative : BaseIO (Array Name)

/-- The syntax kinds of the constructs that read the whole name map (`noteAllResolved`). -/
def resolvedAllConstructs : BaseIO (Array Name) :=
  if Internal.isStage0 () then pure #[] else resolvedAllConstructsNative

@[extern "lean_usage_header_constructs"]
private opaque headerConstructsNative : BaseIO (Array (Name × Name))

/-- The (module, syntax kind) pairs of the header reads (`noteUsageHeaders`) a construct made. -/
def headerConstructs : BaseIO (Array (Name × Name)) :=
  if Internal.isStage0 () then pure #[] else headerConstructsNative

-- The `never_extract` hooks below are public: importers inline their wrappers, and a private declaration's tags
-- are not exported, so an importer would extract `usageReadsEnabledNative ()` as a closed term computed once.
@[never_extract, extern "lean_usage_reads_enabled"]
def usageReadsEnabledNative (_ : Unit) : Bool := false

/-- Whether imported-read recording is on; always false in stage0, which has no imported-read
hooks or extension metadata. -/
@[inline, never_extract]
def usageReadsEnabled (_ : Unit) : Bool :=
  !Internal.isStage0 () && usageReadsEnabledNative ()

@[extern "lean_usage_enable_reads"]
private def enableUsageReadsNative : BaseIO Unit := pure ()

/-- Starts imported-read recording, before the imports load (`Elab.processHeaderCore`), so that the reads import-time
hooks make are recorded. Never switches it off. -/
@[inline] def enableUsageReads : BaseIO Unit :=
  unless Internal.isStage0 () do enableUsageReadsNative

@[never_extract, extern "lean_usage_note_found"]
def noteFoundNative {α : Type u} (n : @& Name) (x : α) : α := x

/-- Marks a declaration's kernel data as read, independently of term uses, through an accessor the recorder cannot
name: the trace asks it under every selector that could have served it (R6). A reader that knows its accessor calls
`noteFoundIn`, `noteFoundPrivate` or `noteFoundProvider` instead. -/
@[inline, never_extract]
def noteFound {α : Type u} (n : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteFoundNative n x

@[never_extract, extern "lean_usage_note_const_views"]
private def noteConstViewsNative {α : Type u} (priv pub : @& α) : BaseIO Unit := pure ()

/-- Registers the roots of the compile's two imported-constants views, the private base's and the public base's
(`finalizeImport`), so that a by-name read through either is recorded with its selector (`noteFoundIn`). Only the first
registration while imported reads are recorded counts: that is the compile's own import. -/
@[inline] def noteConstViews {α : Type u} (priv pub : @& α) : BaseIO Unit :=
  unless Internal.isStage0 () do noteConstViewsNative priv pub

@[never_extract, extern "lean_usage_note_found_in"]
def noteFoundInNative {α : Type u} {β : Type v} (root : @& α) (n : @& Name) (x : β) : β := x

/-- `noteFound` for a lookup of `n` in the imported-constants view `root`: the selector of the view it is
(`noteConstViews`), `publicConst` for the public base's, `privateConst` for the private base's; under every selector
when it is neither. -/
@[inline, never_extract]
def noteFoundIn {α : Type u} {β : Type v} (root : @& α) (n : @& Name) (x : β) : β :=
  if Internal.isStage0 () then x else noteFoundInNative root n x

@[never_extract, extern "lean_usage_note_found_private"]
def noteFoundPrivateNative {α : Type u} (n : @& Name) (x : α) : α := x

/-- `noteFound` for a read of `n`'s loaded data whatever the exporting scope, such as an extension's imported state
keyed by declaration: selector `privateConst`. -/
@[inline, never_extract]
def noteFoundPrivate {α : Type u} (n : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteFoundPrivateNative n x

@[never_extract, extern "lean_usage_note_found_provider"]
def noteFoundProviderNative {α : Type u} (n : @& Name) (x : α) : α := x

/-- `noteFound` for a read of `n` through the module that provides it (`getModuleIdxFor?`): selector `provider`. -/
@[inline, never_extract]
def noteFoundProvider {α : Type u} (n : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteFoundProviderNative n x

@[never_extract, extern "lean_usage_note_found_all"]
def noteFoundAllNative {α : Type u} (x : α) : α := x

/-- Marks an all-at-once read of imported kernel data. -/
@[inline, never_extract]
def noteFoundAll {α : Type u} (x : α) : α :=
  if Internal.isStage0 () then x else noteFoundAllNative x

/-- The `noteUsageState` kind of public access to a persistent extension's `EnvExtension` wrapper
(`EnvExtension.getState`, `modifyState`), which hands out every module's entries: every persistent extension
records it. -/
def usageStateWrapper : UInt8 := 1

/-- The `noteUsageState` kind of a public read of a persistent extension's state (`getState`). -/
def usageStatePublic : UInt8 := 2

/-- The `noteUsageState` kind of the extension's exporter reading its state. -/
def usageStateExporter : UInt8 := 4

/-- Not a `noteUsageState` kind: the registration bit that selects a persistent extension for the
all-extension-entries accessor (`ModuleData.entries`), set for an extension whose module arrays need a record of
their own there (`ImportReadPolicy.moduleEntries`). -/
def usageEntriesMember : UInt8 := 8

/-- Not a `noteUsageState` kind: the registration bit of an extension whose read policy keeps `declKeyed`, which only
a registration the toolchain built every function of keeps (`ToolchainMark`): its state's local part holds the
module's own entries alone, so that a precise reader may read it raw (`usageDeclKeyed`). -/
def usageDeclKeyedMember : UInt8 := 16

@[never_extract, extern "lean_usage_decl_keyed"]
def usageDeclKeyedNative (extIdx : @& Nat) : Bool := true

/-- Whether the persistent extension at state index `extIdx` was registered with `usageDeclKeyedMember`; true in
stage0, which registers none. It allocates nothing, as `usageRegisteredDescriptor`. -/
@[inline, never_extract]
def usageDeclKeyed (extIdx : @& Nat) : Bool :=
  Internal.isStage0 () || usageDeclKeyedNative extIdx

@[never_extract, extern "lean_usage_note_decl"]
def noteUsageDeclNative {α : Type u} (ext n : @& Name) (x : α) : α := x

/-- Records a declaration-extension lookup, using K1 for the own-digest tables. -/
@[inline, never_extract]
def noteUsageDecl {α : Type u} (ext n : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteUsageDeclNative ext n x

@[never_extract, extern "lean_usage_note_module"]
def noteUsageModuleNative {α : Type u} (ext mod : @& Name) (x : α) : α := x

/-- Records a per-module extension read, keyed by module name, not environment-local index. -/
@[inline, never_extract]
def noteUsageModule {α : Type u} (ext mod : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteUsageModuleNative ext mod x

@[never_extract, extern "lean_usage_note_headers"]
def noteUsageHeadersNative {α : Type u} (modules : @& Array Name) (x : α) : α := x

/-- Records the modules whose ordered header data an imported module-data view exposes. -/
@[inline, never_extract]
def noteUsageHeaders {α : Type u} (modules : @& Array Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteUsageHeadersNative modules x

@[never_extract, extern "lean_usage_note_state"]
def noteUsageStateNative {α : Type u} (extIdx : @& Nat) (ext : @& Name) (kind : UInt8)
    (x : α) : α := x

/-- Records a read of an extension's imported state when the read policy its registration gave it holds `kind`
(`registerPersistentEnvExtension`). -/
@[inline, never_extract]
def noteUsageState {α : Type u} (extIdx : @& Nat) (ext : @& Name) (kind : UInt8) (x : α) : α :=
  if Internal.isStage0 () then x else noteUsageStateNative extIdx ext kind x

@[never_extract, extern "lean_usage_registered_descriptor"]
def usageRegisteredDescriptorNative {α : Type u} (extIdx : @& Nat) (kind : UInt8) (d : @& α) : Bool := true

/-- Whether `d` is the descriptor object of kind `kind` that registration made for state index `extIdx`
(`EnvExtension.registerUsageDescriptorNative`): the same object, not a copy; true in stage0, which registers none. It
allocates nothing, so that a check made only while reads are recorded leaves the heartbeats as they are with recording
off. -/
@[inline, never_extract]
def usageRegisteredDescriptor {α : Type u} (extIdx : @& Nat) (kind : UInt8) (d : @& α) : Bool :=
  Internal.isStage0 () || usageRegisteredDescriptorNative extIdx kind d

@[never_extract, extern "lean_usage_note_refused"]
def noteUsageRefusedNative {α : Type u} (ext : @& Name) (x : α) : α := x

/-- Records that a reader refused a descriptor of extension `ext` (`EnvExtension.refuseDescriptor`). The usage writer
names each refusal in the record's `sealedReads` (`refusedDescriptor.<ext>`), so that no module whose compile was
refused a read is kept, nor any importer of it (LINUX-2693). -/
@[inline, never_extract]
def noteUsageRefused {α : Type u} (ext : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteUsageRefusedNative ext x

@[extern "lean_usage_refused_names"]
private def usageRefusedNamesNative : BaseIO (Array Name) := pure #[]
/-- The extensions whose descriptor a reader refused in this process (`noteUsageRefused`). -/
@[inline] def usageRefusedNames : BaseIO (Array Name) :=
  if Internal.isStage0 () then pure #[] else usageRefusedNamesNative

@[never_extract, extern "lean_usage_note_scope"]
def noteUsageScopeNative {α : Type u} (ext ns : @& Name) (x : α) : α := x

/-- Records a read of one namespace's entries of an extension: a scoped extension's activation, or a query of
one namespace of a `namespaceKeyed` extension. -/
@[inline, never_extract]
def noteUsageScope {α : Type u} (ext ns : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteUsageScopeNative ext ns x

@[never_extract, extern "lean_usage_note_instance"]
def noteUsageInstanceNative {α : Type u} (cls : @& Name) (x : α) : α := x

/-- Records the class whose instances synthesis reads. -/
@[inline, never_extract]
def noteUsageInstance {α : Type u} (cls : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteUsageInstanceNative cls x

@[never_extract, extern "lean_usage_note_module_member"]
def noteModuleMemberNative {α : Type u} (mod : @& Name) (x : α) : α := x

/-- Records the `module` question (C1 row 19): whether `mod` is in the closure, and at which level. -/
@[inline, never_extract]
def noteModuleMember {α : Type u} (mod : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteModuleMemberNative mod x

@[never_extract, extern "lean_usage_note_module_list"]
def noteModuleListNative {α : Type u} (x : α) : α := x

/-- Records the `modules` question (C1 row 20): a read of the closure's module names with their levels. -/
@[inline, never_extract]
def noteModuleList {α : Type u} (x : α) : α :=
  if Internal.isStage0 () then x else noteModuleListNative x

@[never_extract, extern "lean_usage_note_import_all_modules"]
def noteImportAllModulesNative {α : Type u} (x : α) : α := x

/-- Records the `modules` question's `importAll` field (C1 row 20): a read of the closure modules whose effective import
has `importAll` (`EnvironmentHeader.importAllModules`), with their levels. -/
@[inline, never_extract]
def noteImportAllModules {α : Type u} (x : α) : α :=
  if Internal.isStage0 () then x else noteImportAllModulesNative x

@[never_extract, extern "lean_usage_note_module_idx"]
def noteModuleIdxNative {α : Type u} (mod : @& Name) (x : α) : α := x

/-- Records the `moduleIdx` question (C1 row 21): a read of `mod`'s position in the import order as a number. -/
@[inline, never_extract]
def noteModuleIdx {α : Type u} (mod : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteModuleIdxNative mod x

@[never_extract, extern "lean_usage_note_module_order"]
def noteModuleOrderNative {α : Type u} (a b : @& Name) (x : α) : α := x

/-- Records the `moduleOrder` question (C1 row 22): which of `a` and `b` comes first in the import order. -/
@[inline, never_extract]
def noteModuleOrder {α : Type u} (a b : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteModuleOrderNative a b x

@[never_extract, extern "lean_usage_note_toolchain_info"]
def noteToolchainInfoNative {α : Type u} (x : α) : α := x

/-- Records the `toolchainInfo` question (C1 row 23): a read of the toolchain's githash. Native readers call
`lean_usage_note_toolchain_info` (`src/library/usage_digest.cpp`). -/
@[inline, never_extract]
def noteToolchainInfo {α : Type u} (x : α) : α :=
  if Internal.isStage0 () then x else noteToolchainInfoNative x

@[never_extract, extern "lean_usage_note_modules_under_any_runtime_ir"]
def noteModulesUnderAnyRuntimeIRNative {α : Type u} (pfx : @& Name) (x : α) : α := x

/-- Records the `modulesUnder` question of prefix `pfx` with field `anyRuntimeIR` (C1 row 24): whether a closure
module under `pfx` has IR for run time. -/
@[inline, never_extract]
def noteModulesUnderAnyRuntimeIR {α : Type u} (pfx : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteModulesUnderAnyRuntimeIRNative pfx x
/-! Index keys (LINUX-4034, Key 2 of LINUX-2693's finer keys): the queries a reader makes of simp sets, simprocs, grind
theorems and instances (`ModuleUsage.TreeQueries`). -/

/-- The tag of the indexed extension named `ext` in its state (`SimpTheorems.usageTree`, `Simprocs.usageTree`): the
name's hash, never `0`, which marks a tree of no indexed extension. -/
@[inline] def usageTreeTag (ext : Name) : UInt64 :=
  if ext.hash == 0 then 1 else ext.hash

/-- The id of trie `trie` of the indexed extension whose tag is `tag` (`usageTreeTag`), as a query records the
tree it ran on: `0` when `tag` is `0`, the tag of a tree that holds no indexed extension's entries (a `simp only` set, a
local index). A simp set's or simproc set's `pre` trie is `0`, its `post` trie `1`; the instance table is trie `0`. -/
@[inline] def usageTreeId (tag trie : UInt64) : UInt64 :=
  if tag == 0 then 0 else
    let h := mixHash tag (trie + 1)
    if h == 0 then 1 else h

@[never_extract, extern "lean_usage_tree_root"]
def noteTreeRootNative {α : Type u} (e : @& Expr) (code : UInt64) (args : @& Array Expr) (tree : UInt64) (flags : UInt8)
    (x : α) : α := x

/-- Records that a discrimination-tree retrieval on the tree `tree` (`usageTreeId`) starts at the query term `e`, whose
root key has code `code` (`Lean.Meta.DiscrTree.Key.usageCode`) and children `args`. Every retrieval calls it, those on
no indexed extension's tree with `tree = 0`, so that the keys it computes (`noteTreeKey`) never reach another query's
record. `flags`: bit 1 for a unification retrieval (`getUnify`), else strict (`getMatch`). The recorder keeps no
reference to a query's nodes: it knows a node by its address and its expression data, and a child the retrieval drops
unkeyed (`noteTreeSkip`) keeps its position from a later node at the same address (`src/library/usage_digest.cpp`,
`tree_id`).
Not inlined: the retrieval sees one call that returns `x`, with no branch, so its code reuses the same cells and
allocates what it allocated without the recorder. -/
@[noinline, never_extract]
def noteTreeRoot {α : Type u} (e : @& Expr) (code : UInt64) (args : @& Array Expr) (tree : UInt64) (flags : UInt8)
    (x : α) : α :=
  if Internal.isStage0 () then x else noteTreeRootNative e code args tree flags x

@[never_extract, extern "lean_usage_tree_key"]
def noteTreeKeyNative {α : Type u} (e : @& Expr) (code : UInt64) (args : @& Array Expr) (flags : UInt8) (x : α) :
    α := x

/-- Records that the retrieval begun last on this thread (`noteTreeRoot`) computed the key with code `code` and the
children `args` for its node `e`; `flags` as for `noteTreeRoot`. Not inlined, as `noteTreeRoot`. -/
@[noinline, never_extract]
def noteTreeKey {α : Type u} (e : @& Expr) (code : UInt64) (args : @& Array Expr) (flags : UInt8) (x : α) : α :=
  if Internal.isStage0 () then x else noteTreeKeyNative e code args flags x

@[never_extract, extern "lean_usage_tree_skip"]
def noteTreeSkipNative {α : Type u} (es : @& Array Expr) (flags : UInt8) (x : α) : α := x

/-- Records that the retrieval begun last on this thread (`noteTreeRoot`) drops the children `es` without computing
their keys (a star edge, a key that matches no edge, a path that ends): called while it still holds them, so that the
recorder notes what each was before the compile can free it, and a node allocated later at a dropped child's address
never takes the child's position. `flags` as for `noteTreeRoot`. Not inlined, as `noteTreeRoot`. -/
@[noinline, never_extract]
def noteTreeSkip {α : Type u} (es : @& Array Expr) (flags : UInt8) (x : α) : α :=
  if Internal.isStage0 () then x else noteTreeSkipNative es flags x

@[never_extract, extern "lean_usage_tree_end"]
def noteTreeEndNative {α : Type u} (e : @& Expr) (x : α) : α := x

/-- Ends the query whose root is `e` and records its key tree with its tree. A query an exception ends is recorded
later, of the keys it computed (`src/library/usage_digest.cpp`). Not inlined, as `noteTreeRoot`. Each recorded
retrieval passes its root here after its walk, recording on or off, so the root and every field of it live until the
query ends: the recorder relies on it to claim a held child's position without a content hash
(`tree_slot::held`). -/
@[noinline, never_extract]
def noteTreeEnd {α : Type u} (e : @& Expr) (x : α) : α :=
  if Internal.isStage0 () then x else noteTreeEndNative e x

@[never_extract, extern "lean_usage_tree_bucket"]
def noteTreeBucketNative {α : Type u} (tree : UInt64) (code : UInt64) (x : α) : α := x

/-- Records a read of the whole root bucket with key code `code` of the tree `tree` (`getMatchLiberal`,
`getMatchWithExtra`'s root look-ups); nothing for `tree = 0`. Not inlined, as `noteTreeRoot`. -/
@[noinline, never_extract]
def noteTreeBucket {α : Type u} (tree : UInt64) (code : UInt64) (x : α) : α :=
  if Internal.isStage0 () then x else noteTreeBucketNative tree code x

@[never_extract, extern "lean_usage_tree_returned"]
def noteTreeReturnedNative {α : Type u} (tree : UInt64) (h : UInt64) (x : α) : α := x

/-- Records that a retrieval on the tree `tree` (`usageTreeId`) returned an entry named `n` (its origin's or its
declaration's name); nothing for `tree = 0`. The usage writer's self-check: an imported entry so named that no recorded
query of the tree selects makes the record of its extension whole. Not inlined, as `noteTreeRoot`. -/
@[noinline, never_extract]
def noteTreeReturned {α : Type u} (tree : UInt64) (n : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteTreeReturnedNative tree n.hash x

/-- `noteTreeReturned` by an identity `h` that the caller computes instead of a name's hash: a simp theorem's name with
its orientation (`Meta.Origin.returnedId`), which an imported entry's names hold beside its name. Not inlined, as
`noteTreeRoot`. -/
@[noinline, never_extract]
def noteTreeReturnedId {α : Type u} (tree : UInt64) (h : UInt64) (x : α) : α :=
  if Internal.isStage0 () then x else noteTreeReturnedNative tree h x

@[never_extract, extern "lean_usage_note_tree_keyed"]
def noteTreeKeyedNative {α : Type u} (ext : @& Name) (x : α) : α := x

/-- Records that the state of indexed extension `ext` was read by key, attributed to the reading command (read kind 24,
`AttributedRead`): the question trace's writer asks the extension's `whole` question for it until S5a asks `index`
questions of the reader's recorded queries, names and symbols (`ModuleUsage.treeKeyedQuestions`). Only toolchain code
that never lists a tree or hands the state on to other code reads by key (`SimpExtension.getTheoremsByKey` and its
siblings), so the queries are all it observes. This and the recorders below are called, not inlined, as `noteTreeKey`:
the caller's code keeps its cell reuse. -/
@[noinline, never_extract]
def noteTreeKeyed {α : Type u} (ext : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteTreeKeyedNative ext x

@[never_extract, extern "lean_usage_note_tree_whole"]
def noteTreeWholeNative {α : Type u} (tag : UInt64) (x : α) : α := x

/-- Records a whole read of the indexed extension whose tag is `tag` (`usageTreeTag`), as a public getter of its state
records one: the running simp set's accessors (`Simp.Context.simpTheorems`, LINUX-4034's seal) hand on a set that is
that extension's state. Nothing for `tag = 0`, a set built in the module. -/
@[noinline, never_extract]
def noteTreeWhole {α : Type u} (tag : UInt64) (x : α) : α :=
  if Internal.isStage0 () || tag == 0 then x else noteTreeWholeNative tag x

@[never_extract, extern "lean_usage_note_tree_name"]
def noteTreeNameNative {α : Type u} (h : UInt64) (x : α) : α := x

/-- Records that a reader asked an index about the name `n` (whether it is a lemma, unfolded, erased, ...). -/
@[noinline, never_extract]
def noteTreeName {α : Type u} (n : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteTreeNameNative n.hash x

@[never_extract, extern "lean_usage_note_tree_symbol"]
def noteTreeSymbolNative {α : Type u} (h : UInt64) (x : α) : α := x

/-- Records that grind found the symbol `n`, whose theorems it may then activate. -/
@[noinline, never_extract]
def noteTreeSymbol {α : Type u} (n : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteTreeSymbolNative n.hash x

@[extern "lean_usage_read_record_off_test"]
private opaque readRecordOffTestNative (reader : UInt8) : Bool

/-- Whether the test switch `LEAN_USAGE_READ_RECORD_OFF_TEST` (read once at startup, `src/library/usage_digest.cpp`)
names reader `reader`, which then records nothing of what it reads: the removal control of that reader's record
(LINUX-4034, tests/lake/tests/usageCutoffRemovalControls). `0` `Simp.getMatchingSimpTheorems`, `1`
`Simp.Context.isErased`, `2` `Simp.Context.isDeclToUnfold`, `3` `Simp.Context.isLetDeclToUnfold`, `4`
`getGlobalInstancesByKey`, each named by its last component. -/
@[inline] def readRecordOffTest (reader : UInt8) : Bool :=
  if Internal.isStage0 () then false else readRecordOffTestNative reader

/-- Records a read of the declaration of the simproc `decl` (`noteFound`), which ran: its code decides the step even
when it declines. A simproc reads the running simp set only through its recorded readers (LINUX-4034's seal), so its
run records nothing else. One call, not inlined, so the simp loop that tries simprocs keeps its code. -/
@[noinline, never_extract]
def noteSimprocTried {α : Type u} (decl : @& Name) (x : α) : α :=
  -- usage precision: exact
  -- usage selector: publicConst, privateConst, provider
  noteFound decl x

@[extern "lean_usage_found_names"]
private def foundNamesNative : BaseIO (Array Name) := pure #[]
@[inline] def foundNames : BaseIO (Array Name) :=
  if Internal.isStage0 () then pure #[] else foundNamesNative
@[extern "lean_usage_found_all"]
private def foundAllNative : BaseIO Bool := pure false
@[inline] def foundAll : BaseIO Bool :=
  if Internal.isStage0 () then pure false else foundAllNative
@[extern "lean_usage_read_decls"]
private def usageReadDeclsNative : BaseIO (Array (Name × Name)) := pure #[]
@[inline] def usageReadDecls : BaseIO (Array (Name × Name)) :=
  if Internal.isStage0 () then pure #[] else usageReadDeclsNative
@[extern "lean_usage_read_modules"]
private def usageReadModulesNative : BaseIO (Array (Name × Name)) := pure #[]
@[inline] def usageReadModules : BaseIO (Array (Name × Name)) :=
  if Internal.isStage0 () then pure #[] else usageReadModulesNative
@[extern "lean_usage_read_states"]
private def usageReadStatesNative : BaseIO (Array Name) := pure #[]
@[inline] def usageReadStates : BaseIO (Array Name) :=
  if Internal.isStage0 () then pure #[] else usageReadStatesNative
@[extern "lean_usage_read_scopes"]
private def usageReadScopesNative : BaseIO (Array (Name × Name)) := pure #[]
@[inline] def usageReadScopes : BaseIO (Array (Name × Name)) :=
  if Internal.isStage0 () then pure #[] else usageReadScopesNative
@[extern "lean_usage_read_instances"]
private def usageReadInstancesNative : BaseIO (Array Name) := pure #[]
@[inline] def usageReadInstances : BaseIO (Array Name) :=
  if Internal.isStage0 () then pure #[] else usageReadInstancesNative
@[extern "lean_usage_read_headers"]
private def usageReadHeadersNative : BaseIO (Array Name) := pure #[]
@[inline] def usageReadHeaders : BaseIO (Array Name) :=
  if Internal.isStage0 () then pure #[] else usageReadHeadersNative
@[extern "lean_usage_tree_queries"]
private def usageTreeQueriesNative : BaseIO (Array (Array UInt64)) := pure #[]
/-- The distinct queries recorded so far, in no particular order: each `[tree, kind, words...]`, with `tree` its tree
(`usageTreeId`) and `kind` `0` for a strict query, `1` for a unification query, each with its key codes in preorder,
`2` for a read of the root bucket of the one code that follows, and `3` for a returned entry, the hash of its name
(`noteTreeReturned`). -/
@[inline] def usageTreeQueries : BaseIO (Array (Array UInt64)) :=
  if Internal.isStage0 () then pure #[] else usageTreeQueriesNative
@[extern "lean_usage_tree_complete"]
private def usageTreeCompleteNative : BaseIO Bool := pure false
/-- Whether the recorder kept every distinct query (it keeps at most 100,000). -/
@[inline] def usageTreeComplete : BaseIO Bool :=
  if Internal.isStage0 () then pure false else usageTreeCompleteNative
@[extern "lean_usage_tree_keyed"]
private def usageTreeKeyedNative : BaseIO (Array Name) := pure #[]
/-- The indexed extensions read by key (`noteTreeKeyed`). -/
@[inline] def usageTreeKeyed : BaseIO (Array Name) :=
  if Internal.isStage0 () then pure #[] else usageTreeKeyedNative
@[extern "lean_usage_tree_names"]
private def usageTreeNamesNative (_symbols : UInt8) : BaseIO (Array UInt64) := pure #[]
/-- The hashes of the names a reader asked an index about (`noteTreeName`), with `symbols := 1` those of the grind
symbols it found (`noteTreeSymbol`). -/
@[inline] def usageTreeNames (symbols : UInt8) : BaseIO (Array UInt64) :=
  if Internal.isStage0 () then pure #[] else usageTreeNamesNative symbols
@[extern "lean_usage_tree_whole_reads"]
private def usageTreeWholeReadsNative : BaseIO (Array (UInt64 × UInt64)) := pure #[]
/-- The whole reads of indexed extensions that a running simp set's accessors made (`noteTreeWhole`): each
`(command, tag)` (`usageCommand`, `usageTreeTag`), once per thread and command, in the order recorded. -/
@[inline] def usageTreeWholeReads : BaseIO (Array (UInt64 × UInt64)) :=
  if Internal.isStage0 () then pure #[] else usageTreeWholeReadsNative

@[extern "lean_usage_command"]
private opaque usageCommandNative : BaseIO UInt64
/-- The command the calling thread's recorded reads are attributed to: 0 while the thread runs no command's work, 1
for the compile's work outside its commands (its header and its outputs), `k + 2` for command `k` of the module. -/
@[inline] def usageCommand : BaseIO UInt64 :=
  if Internal.isStage0 () then pure 0 else usageCommandNative
@[extern "lean_usage_set_command"]
private opaque usageSetCommandNative (cmd : UInt64) : BaseIO Unit
@[inline] def usageSetCommand (cmd : UInt64) : BaseIO Unit :=
  unless Internal.isStage0 () do usageSetCommandNative cmd

/-- Runs `act` with the calling thread's reads attributed to `cmd` (`usageCommand`), then attributes them to what they
were attributed to before. A task that does a command's work runs under the command its spawner had, captured when the
task was made. -/
@[inline] def withUsageCommand {m : Type → Type} {α : Type} [Monad m] [MonadFinally m] [MonadLiftT BaseIO m]
    (cmd : UInt64) (act : m α) : m α := do
  let prev ← usageCommand
  usageSetCommand cmd
  try act finally usageSetCommand prev

/-- A read the recorders attributed to a command (`usageCommand`): the first time the reading thread recorded it in
that command. `kind` names the recorder (`src/library/usage_digest.cpp`, `attributed_kind`): 1 `noteFound`, 2
`noteResolved`, 3 `noteUsageDecl` (`a` the extension, `b` the declaration), 4 `noteUsageModule` (extension, module), 5
`noteUsageScope` (extension, namespace), 6 `noteUsageState` and `ModuleData.entries` (extension), 7 `noteUsageInstance`,
8 `noteUsageHeaders` (one row per module), 9 a kernel unfolding (`lean_usage_note_body_read`), 10 `noteFoundAll`, 11
`noteAllResolved`, 12 `noteModuleMember`, 13 `noteModuleList`, 14 `noteModuleIdx`, 15 `noteModuleOrder`, 16
`noteToolchainInfo`, 17 `noteModulesUnderAnyRuntimeIR` (the prefix), 18 `noteFoundIn` through the public base's view,
19 `noteFoundIn` through the private base's view and `noteFoundPrivate`, 20 `noteFoundProvider`, 21 `noteResolvedIn`
(and the lookup of 18) through the public base's view, 22 `noteResolvedIn` (and the lookup of 19) through the private
base's view, 23 `noteImportAllModules`, 24 `noteTreeKeyed` (the indexed extension). An absent key is
`Name.anonymous`. -/
structure AttributedRead where
  cmd : UInt64
  kind : UInt8
  a : Name
  b : Name

@[extern "lean_usage_attributed_reads"]
private opaque attributedReadsNative : BaseIO (Array (UInt64 × UInt8 × Name × Name))
/-- Every read the recorders attributed, in the order recorded; a read can occur once per thread that made it. -/
def attributedReads : BaseIO (Array AttributedRead) := do
  if Internal.isStage0 () then return #[]
  return (← attributedReadsNative).map fun (cmd, kind, a, b) => { cmd, kind, a, b }

@[extern "lean_usage_command_times"]
private opaque usageCommandTimesNative : BaseIO (Array (UInt64 × UInt64 × UInt64))
/-- Per command (`usageCommand`'s value) that any thread worked under: the thread CPU nanoseconds and the heartbeats its
threads spent while it was theirs, in order of command; for measurement only (`.qtimes`). -/
def usageCommandTimes : BaseIO (Array (UInt64 × UInt64 × UInt64)) :=
  if Internal.isStage0 () then pure #[] else usageCommandTimesNative

/-- See `recordCompilerCode`. -/
private builtin_initialize compilerCodeRef : IO.Ref Bool ← IO.mkRef false

/--
Records that a compile in this process ran code or read state the module's used names do not cover: passes or
constant folders beyond the built-in ones (`Lean.Compiler.LCNF.PassManager.run`), an implementation of `compileDecls`
other than the compiler's own or reserved-name predicates other than those an environment starts with
(`Lean.runCompileDecls`), a predicate a plugin registers (`Lean.registerReservedNamePredicate`), or instance
resolution inside the compile (`recordIfCompiling`). The module's question trace then asks the `extra` question of
every closure module (`ModuleUsage.writeTrace`). Never cleared. Unlike the other recorders it
does not wait for `enableUsageRecording`: plugins are loaded before `runFrontend` switches recording on.
-/
def recordCompilerCode : BaseIO Unit :=
  compilerCodeRef.set true

/-- Whether `recordCompilerCode` ran in this process. -/
def compilerCodeSeen : BaseIO Bool :=
  compilerCodeRef.get

/-- Whether a plugin's initializers are running (`withPluginLoading`). -/
private builtin_initialize pluginLoadingRef : IO.Ref Bool ← IO.mkRef false

/-- Whether the toolchain's own registrations are over (`sealToolchainCode`). -/
private builtin_initialize toolchainSealedRef : IO.Ref Bool ← IO.mkRef false
/-- Snapshots to take when the toolchain's registrations are sealed (`registerSealedState`). -/
private builtin_initialize sealHooksRef : IO.Ref (Array (BaseIO (BaseIO Bool))) ← IO.mkRef #[]
/-- The checks the snapshots returned: each tells whether its state changed after the seal. -/
private builtin_initialize sealChecksRef : IO.Ref (Array (BaseIO Bool)) ← IO.mkRef #[]

/-- Seals the toolchain's own registrations (LINUX-2693 Key 2): everything registered from now on comes from a plugin
or an imported module, not from the toolchain. Called before a plugin's initializers run (`withPluginLoading`) and when
usage recording starts, before the compile's imports run theirs (`ModuleUsage.prepareReadRecording`). Takes each
registered snapshot (`registerSealedState`) the first time. -/
def sealToolchainCode : BaseIO Unit := do
  if (← toolchainSealedRef.get) then return
  toolchainSealedRef.set true
  sealChecksRef.set (← (← sealHooksRef.get).mapM id)

/-- Whether the toolchain's own registrations are sealed (`sealToolchainCode`). -/
def toolchainSealed : BaseIO Bool :=
  toolchainSealedRef.get

/-- Registers `snapshot`, which `sealToolchainCode` runs: it reads a state only the toolchain should set up (a table of
builtin callbacks) and returns a check that tells whether that state changed since. For toolchain initializers, before
the seal. -/
def registerSealedState (snapshot : BaseIO (BaseIO Bool)) : IO Unit := do
  unless (← toolchainSealedRef.get) do sealHooksRef.modify (·.push snapshot)

/-- Whether a state registered with `registerSealedState` changed after the seal. -/
def sealedStateChanged : BaseIO Bool := do
  (← sealChecksRef.get).anyM id

private unsafe def refSnapshotUnsafe {α : Type} (r : IO.Ref α) : BaseIO (BaseIO Bool) := do
  -- The snapshot keeps `a` alive, so no later write can update it in place: a write leaves another object in `r`.
  let a ← r.get
  return return ptrAddrUnsafe a != ptrAddrUnsafe (← r.get)

/-- A snapshot of `r` for `registerSealedState`: its check tells whether `r` holds another object than when the snapshot
was taken. Outside compiled code it always reports a change. -/
@[implemented_by refSnapshotUnsafe]
private def refSnapshot {α : Type} (_r : IO.Ref α) : BaseIO (BaseIO Bool) :=
  pure (pure true)

/-- Registers the table `r`, which only the toolchain's initializers should write, with `registerSealedState`: a write
after the seal (a plugin or an imported module replacing a builtin callback) shows in `sealedStateChanged`. -/
def registerSealedRef {α : Type} (r : IO.Ref α) : IO Unit :=
  registerSealedState (refSnapshot r)

/-- Runs `act`, a plugin's initializers (`Lean.loadPlugin`), marked as such for `pluginLoading`. The toolchain's
registrations are sealed first (`sealToolchainCode`): what a plugin registers is not the toolchain's. -/
def withPluginLoading (act : IO α) : IO α := do
  sealToolchainCode
  pluginLoadingRef.set true
  try act finally pluginLoadingRef.set false

/-- Whether a plugin's initializers are running: state they set up before an environment exists is part of every
environment created afterwards, unlike that of an imported module's initializers. -/
def pluginLoading : BaseIO Bool :=
  pluginLoadingRef.get

/-- The option `Lean.Compiler.LCNF.main` sets while it compiles. Not a registered option: only `main` sets it,
`PassManager.run` drops it from the options it stores for a postponed compile, and `recordIfCompiling` and
`recordHintsIfCompiling` read it. -/
def inCompileOption : Name := `_inCompile

/-- Records compiler code (`recordCompilerCode`) if `opts` are a compile's (`inCompileOption`). Instance resolution
calls it: it reads the instance table, its priorities and scoped activation, which no used name records. -/
def recordIfCompiling (opts : Options) : BaseIO Unit := do
  if opts.get inCompileOption false then recordCompilerCode

/-- The unification hints that matched inside a compile in this process (`recordHintsIfCompiling`). -/
private builtin_initialize compileHintsRef : IO.Ref NameSet ← IO.mkRef {}

/-- Records `hints`, the unification hints that match a query, if `opts` are a compile's (`inCompileOption`). A hint
from an imported module with digests makes the trace ask the `extra` question of every closure module (`writeTrace`):
the hint table is cross-module state no used name records. A toolchain hint is pinned by the Lean githash, and an
instance it resolves is recorded by `recordIfCompiling`. -/
def recordHintsIfCompiling (opts : Options) (hints : Array Name) : BaseIO Unit := do
  if opts.get inCompileOption false then compileHintsRef.modify fun s => hints.foldl (·.insert ·) s

/-- The unification hints recorded by `recordHintsIfCompiling`. -/
def compileHints : BaseIO NameSet :=
  compileHintsRef.get

/-- The constants of `e`, as `Expr.foldConsts` visits them (its `const` names and the structure names of its `proj`
nodes), collected natively (`src/library/usage_digest.cpp`): each name object once, in no particular order. -/
@[extern "lean_usage_expr_consts"]
opaque exprConsts (e : @& Expr) : Array Name

/-- `recordDeclConsts`' record: the constants of `decl`'s expressions, each as a recorder may keep it (`usageKeep`).
Not inlined, so that its work stays after the counter read and in the recorder heap. -/
@[noinline] private def recordDeclConstsCore (decl : @& Declaration) : BaseIO Unit := do
  let names : Array Name := Id.run <| decl.foldExprM (fun acc e => pure (acc ++ exprConsts e)) #[]
  for n in names do
    let n ← usageKeep n
    usedByChecksRef.modify (·.insert n)

/-- When recording is on, records the constants of `decl` as used, uncounted and in the recorder heap, as
`recordUncounted` runs a record: a copy of `decl`, which `recordUncounted` would keep, is not needed, as only its
constants are kept. -/
def recordDeclConsts (decl : @& Declaration) : BaseIO Unit := do
  if (← usageRecordingRef.get) then
    let heartbeats ← IO.getNumHeartbeats
    usageHeapEnter
    recordDeclConstsCore decl
    usageHeapLeave
    IO.setNumHeartbeats heartbeats

end Lean
