import Lean
import Lake
import Std

/-!
Census of the seal (LINUX-2693). Lake never keeps a module whose import closure reaches a module of
`Lean.sealedDataModules` through `import all` (`Lake.UsageDecide.sealBreach?`). Five checks over **every module the toolchain
ships** keep that sound. The modules are the `.olean` files of the toolchain's `lib/lean`, not a list of prefixes: each
top-level module (a root: `Init`, `Std`, `Lean`, `Lake`, `LakeMain`, `LeanChecker`, `LeanExport`, `LeanIR`, `Leanc`, and
any other) is imported in a `lean` process of its own, then any module no root reaches. The census fails loudly when it
finds no module, misses one of those nine roots, or leaves a module unscanned, and it prints the roots it found, so a new
root shows up in its output.

S is the private definitions through which code gets import data without a record (V2 requires a record for every
read code makes of an import): those whose type or value mentions `SealedData` (or its implementation), the private
natives (`@[extern]` or `@[implemented_by]`) whose type mentions a sealed type (`SealedData`, `ImportedConsts`,
`ModuleData`, `EnvironmentHeader`), the private definitions that extract a field holding raw extension states from a
structure that holds them (`Lean.ModuleUsage.holdsRawStates`: `Kernel.Environment`, `Environment`, `AsyncConst`,
`ConstPromiseVal`, and `EnvironmentHeader` with its private module-list fields; printed below), in any form, which a
cast or `EnvExtension.getStateImpl` turns into any extension's imported entries (LINUX-2693,
dispatch://LINUX-2693/comment/0cf3b95a-ac7b-4bb8-a778-02cc960ab1e3): a raw projection
(`Expr.proj`) of such a field, the fields' projection functions included, or the use of an eliminator, no-confusion
principle or matcher of such a structure (`takesApart`). Those forms themselves are sealed by their form: Lean's usage
record names each one a compile names (`Lean.ModuleUsage.takesApartConst`, `projectsRawState`). With the unrecorded
readers of import-derived state (`unrecordedSeeds`), that set is closed under "a private declaration of any shipped
module whose value mentions a member of S, or
whose `implemented_by` target is one, and a private native whose extern name is the export name of a member of S" (an
alias of the member's code). A field that a value copies into the same field of a new value of its structure
(`{ s with f := x }` passes `s.g` in `g`'s slot) is moved, not read, so that mention does not count (`readsOf`).
The private implementation of a public reader (its `implemented_by` target) leaves S only when the census proves it
records the read of each environment it reads before it reads (`recordsBeforeRead`): a compile that calls the public
reader names the implementation, and reads with a record (`EnvExtension.getStateUnsafe`; LINUX-2693). Only definitions and opaques, which have code that runs, are members: a constructor builds a value and reads
none, and a theorem, a recursor, an axiom or a type has no code, so naming one reads nothing (a projection of the
environment's header finds the header's private constructor by name). The toolchain ships S as `Lean.sealedDataReaders` and its C symbols as `Lean.sealedDataSymbols`: a compile that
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
6. **No compile copies an allowed reader.** Every allowed reader, and each of the five state accessors (`accessors`),
   that has code is `@[noinline]` and has no stored specialization entry, so neither the toolchain's compile nor a
   workspace's can copy its body, with the call of a member of S in it, into other code: the inliner inlines an imported
   declaration only when it is marked to be inlined or is small and not `@[noinline]` (InlineCandidate.lean:91-95), and
   `inline` of another module's declaration is an error (:51-52); the specializer specializes a call only through the
   callee's stored entry (`saveSpecEntries` stores one only when a parameter causes specialization, SpecInfo.lean:265-273,
   and `@[nospecialize]` stores none). A copy in a workspace's interpreted code would name the member of S, and the
   module the interpreter runs for would be marked although it reads nothing unrecorded. For a declaration with an
   `@[implemented_by]` target, the target is checked: a call compiles to it. Eliminators (auxiliary recursors), which
   compile to case splits, and natives are exempt.
8. **Every public reader of the imports' data records.** The fields of the structures that carry the imports' data
   (`dataStructures`: `Kernel.Environment`, `Environment`, `EnvironmentHeader`) are each classified (`fieldClasses`):
   imported (the header's module lists, the regions), closed (a sealed value, or a type whose public readers record, as
   `ImportedConsts`), or the compile's own. Every public declaration with code, in any shipped module, that reads an
   imported field (its projection, a raw projection, an eliminator or a matcher), itself or through private and
   auxiliary helpers, must apply a recorder itself or through what it calls (a native `lean_usage_note_…` or
   `lean_usage_record_…`), be allowed for check 2 with its reason, or be allowed here (`check8Allowed`). A field with no
   row fails, so a new field is classified when it is added. And every allowed reader whose reason says it records
   ("records …") must apply a recorder.

The shipped lists equal S and its symbols (the symbol stem, the boxed stem, and the export and extern names of each
member), and every seed exists.

Not covered: what C code reads through an `Environment` or `Kernel.Environment` argument, and reading a module's data
from its `.olean` file (`readModuleData`, `CompactedRegion.read`), which is outside the cutoff's guarantee as
`include_str` is.

Planted failures, in this file (outside every listed module), one for each rule: the private `plantedRaw` (check 1),
the private native `plantedPrivateNative` (check 1, through the native seed), the private native `plantedAlias`,
whose extern name is the export name of a member of S (check 1, through the alias rule), the public `plantedPublic`,
which calls
`plantedRaw` (check 2), the public `plantedOpaque`, implemented by an unsealing declaration (check 2, through the
`implemented_by` edge alone), the module `Planted.Forwarder`, an `import all` edge into the list that is added to the
scanned edges (check 3), the public native `plantedNative` (check 4), the private reference `plantedRef` (check 5, with
this file's module taken as listed), `plantedRawNat`, a private helper whose type mentions no sealed type, which S
must reach through its value, and for check 6 the allowed readers `plantedInlineReader` (`@[inline]`),
`plantedSmallReader` (no attribute, a small body), `plantedSpecReader` (`@[noinline]` with an instance parameter, so a
specialization entry is stored) and the control `plantedGoodReader` (`@[noinline, nospecialize]`), which passes; the
constructor of `PlantedBox`, a structure with a `SealedData` field, stays out of S. For the state-array rule,
`PlantedStates` has a raw state array: `plantedCopy`, a `{ s with .. }` update that copies the array unchanged, stays
out of S, and `plantedInspect`, which projects the array and inspects it, joins S, as do `plantedCases` (the
eliminator), `plantedMatch` (a pattern, whose matcher is sealed by its form) and `plantedProj` (a raw projection).
-/

open Lean Elab Command

/-- A private declaration that unseals, outside every module of `sealedDataModules` (check 1's planted failure). -/
private def plantedRaw (_s : Lean.SealedData Nat) : Nat := 0

/-- A public declaration whose code calls an unsealing declaration (check 2's planted failure). -/
def plantedPublic (s : Lean.SealedData Nat) : Nat := plantedRaw s + 1

/-- A private native over a sealed type (check 1's planted failure through the native seed). -/
@[extern "lean_census_planted_private_native"]
private opaque plantedPrivateNative : Lean.ImportedConsts Unit → Nat

/-- A private native alias of a member of S: its extern name is the export name of the toolchain's
`Compiler.LCNF.Specialize.specCacheEntries`, and its type names no sealed type (check 1's planted failure through the
alias rule). -/
@[extern "lean_spec_cache_entries"]
private opaque plantedAlias : Lean.Environment → Option Lean.ModuleHandle → Array (Lean.Expr × Lean.Name)

/-- A private unsealing declaration whose type mentions no sealed type. -/
private def plantedRawNat (n : Nat) : Nat := plantedRaw (Lean.SealedData.mk n)

/-- A planted raw reader of an extension's state: it reaches `plantedRaw`, so it is a member of S. -/
private def plantedStateRaw (ext : Lean.EnvExtension Nat) (env : Lean.Environment) : Nat :=
  plantedRaw (Lean.SealedData.mk (ext.idx + env.header.moduleNames.size))

/-- A private implementation of a public declaration (`plantedRecordPublic`) that records the read of `ext`'s state,
by `ext`'s own index and name, in the environment it reads, before it reads (`noteUsageState`), and reads only `ext`
through the environment the recorder returns: it leaves S (`recordsBeforeRead`), as `EnvExtension.getStateUnsafe`
does. `plantedRawNat`, the implementation of `plantedOpaque`, which reads without a record, stays in S: check 1
reports it; so do SealRedTeam's `lyingRecordImpl`, whose record names another extension than it reads, and
`noRecordImpl`. -/
private unsafe def plantedRecordImpl (ext : Lean.EnvExtension Nat) (env : Lean.Environment) : Nat :=
  let env := Lean.noteUsageState ext.idx ext.name Lean.usageStateWrapper env
  plantedStateRaw ext env

/-- A planted mark producer (`markProducers`): its type ends in a toolchain mark, so the census's rule must find it. -/
private def plantedMark : IO (Option Lean.ToolchainMark) := Lean.mintToolchainMark

/-- The public reader that `plantedRecordImpl` implements. -/
@[implemented_by plantedRecordImpl]
opaque plantedRecordPublic : Lean.EnvExtension Nat → Lean.Environment → Nat

/-- A public declaration linked to an unsealing one by its `implemented_by` edge alone (check 2's planted failure). -/
@[implemented_by plantedRawNat]
opaque plantedOpaque : Nat → Nat

/-- A private reference outside every list (check 5's planted failure, with this file's module taken as sealed). -/
private noncomputable opaque plantedRef : IO.Ref Nat

/-- A public native over a sealed type (check 4's planted failure). -/
@[extern "lean_census_planted_native"]
opaque plantedNative : Lean.SealedData Nat → Nat

/-- An allowed reader that may be inlined (check 6's planted failure). -/
@[inline] def plantedInlineReader (s : Lean.SealedData Nat) : Nat := plantedRaw s + 2

/-- An allowed reader with a small body and no attribute, which the inliner may inline (check 6's planted failure). -/
def plantedSmallReader (s : Lean.SealedData Nat) : Nat := plantedRaw s

/-- An allowed reader that is not inlined but has an instance parameter, so a specialization entry is stored (check 6's
planted failure). -/
@[noinline] def plantedSpecReader {m : Type → Type} [Monad m] (s : Lean.SealedData Nat) : m Nat := pure (plantedRaw s)

/-- The control of check 6: neither inlined nor specialized. -/
@[noinline, nospecialize] def plantedGoodReader {m : Type → Type} [Monad m] (s : Lean.SealedData Nat) : m Nat :=
  pure (plantedRaw s)

/-- A public function that records a read by its descriptor before it refuses a copy (check 7's planted failure). -/
def plantedNoteFirst (ext : Lean.EnvExtension Nat) (env : Lean.Environment) : Lean.Environment :=
  let env := Lean.noteUsageState ext.idx ext.name Lean.usageStateWrapper env
  if ext.refused then Lean.EnvExtension.refuseDescriptor ext.name env else env

/-- A public function that takes a descriptor and records a read by it with no refusal (check 7's planted failure). -/
def plantedNoRefusal (ext : Lean.PersistentEnvExtension Nat Nat Nat) (env : Lean.Environment) : Lean.Environment :=
  ext.recordStateRead env

/-- The control of check 7: it refuses a copy before it records. -/
def plantedRefusesFirst (ext : Lean.EnvExtension Nat) (env : Lean.Environment) : Lean.Environment :=
  if ext.refused then Lean.EnvExtension.refuseDescriptor ext.name env else
  Lean.noteUsageState ext.idx ext.name Lean.usageStateWrapper env

/-- A private structure with a sealed field: its constructor builds sealed data and reads none, so it stays out of S. -/
private structure PlantedBox where
  val : Lean.SealedData Nat

/-- A private structure with a raw state array: its projection `exts` joins S by the state-array rule. -/
private structure PlantedStates where
  exts : Array Lean.EnvExtensionState
  other : Nat

/-- An update that copies the state array unchanged: a move, not a read, so it stays out of S. -/
private def plantedCopy (s : PlantedStates) : PlantedStates := { s with other := 1 }

/-- A public declaration that returns a position as a number (r25's `ModuleIdx`) with no record: the inventory's planted
failure, with one that hides the number behind a type alias and one that hides it in a structure's field. -/
def plantedPos (_ : Lean.Environment) : Option Lean.ModuleIdx := none

def PlantedPosArray := Array Lean.ModuleIdx

def plantedPosArray (_ : Lean.Environment) : PlantedPosArray := #[]

structure PlantedPosBox where
  pos : Lean.ModuleIdx

def plantedPosBox (_ : Lean.Environment) : Option PlantedPosBox := none

/-- The public declarations that return a position as a number (`ModuleIdx`, r25's `Nat`, in their result type), each
with the question its read records, which decides the number. -/
def natPositionReturns : List (Name × String) := [
  (`Lean.Environment.getModuleIdx?, "records the module's membership (getModuleHandle?) and its position \
    (ModuleHandle.toNat: moduleIdx), Environment.lean:1798-1801"),
  (`Lean.Environment.getModuleIdxFor?, "records the name's resolution (getModuleHandleFor?) and the position of the \
    module it names (ModuleHandle.toNat: moduleIdx), Environment.lean:1269-1272"),
  (`Lean.Kernel.Environment.getModuleIdxFor?, "records the name's resolution (getModuleHandleFor?) and the position of \
    the module it names (ModuleHandle.toNat: moduleIdx), Environment.lean:553-556"),
  (`Lean.Environment.const2ModIdx, "records every name's resolution (const2ModHandle: noteAllResolved) and the closure's \
    module list (noteModuleList), which decides every position, Environment.lean:1333-1338")]

/-- The classes whose instances over `ModuleIdx` return no position read from an environment (a comparison, a hash, a
printing, an array index, a literal default, a module reference that records the closure's list). -/
def natPositionClasses : List Name :=
  [``BEq, ``ToString, ``Hashable, ``Inhabited, ``GetElem, ``GetElem?, ``Repr, ``DecidableEq, ``Lean.ModuleRef]

/-- The type a declaration of type `t` returns: `t` without its leading binders. -/
partial def resultType : Expr → Expr
  | .forallE _ _ b _ => resultType b
  | .mdata _ e => resultType e
  | e => e

/-- A function that projects the state array and inspects it: a read, so it joins S. -/
private def plantedInspect (s : PlantedStates) : Nat := s.exts.size

/-- A function that takes the state array apart with the eliminator: it joins S. -/
private def plantedCases (s : PlantedStates) : Nat := s.casesOn fun exts _ => exts.size

/-- A function that takes the state array apart with a pattern, whose matcher is sealed by its form: it joins S. -/
private def plantedMatch (s : PlantedStates) : Nat := match s with | ⟨exts, _⟩ => exts.size

/-- `projExts% s`: the raw projection (`Expr.proj`) of `PlantedStates`'s state array, naming no projection function. -/
elab "projExts% " s:term:max : term => do
  let s ← Lean.Elab.Term.elabTerm s none
  return .proj ``PlantedStates 0 s

/-- A function that projects the state array with a raw projection: it joins S. -/
private def plantedProj (s : PlantedStates) : Nat := (projExts% s : Array Lean.EnvExtensionState).size

/-! SealRedTeam's census shapes (commit 3bbd80d44cec, `usageCutoffSealRedteam/census.lean`), unchanged: a raw
projection built by an elaborator inside a body (`projectedByExpr`) and a reader whose field type names the raw array
through an alias (`aliasReader`) must join S, as the ordinary projection (`projectedNormally`) does, and the copy
(`copiedNormally`) must not. -/
private structure RawBox where
  exts : Array EnvExtensionState
  other : Nat
private abbrev RawAlias := Array EnvExtensionState
private structure AliasBox where
  exts : RawAlias
  other : Nat
elab "rawBoxProj%" : term =>
  return mkLambda `s .default (mkConst ``RawBox) (.proj ``RawBox 0 (.bvar 0))
private def projectedByExpr : RawBox → Array EnvExtensionState := rawBoxProj%
private def projectedNormally (s : RawBox) : Array EnvExtensionState := s.exts
private def copiedNormally (s : RawBox) : RawBox := { s with other := 1 }
private def aliasReader (s : AliasBox) : Nat := s.exts.size

/-! SealRedTeam's second shapes (commit d2de7e414289), unchanged: the public forms of the same reads must fail check 2,
a public native over an alias of a sealed type must fail check 4 as the direct one does, and an implementation that
records another extension (`noteUsageState 0 `forged`) before it reads must stay in S, with its public reader reported,
as the one that records nothing does. -/
def projectedPublicDirect (s : RawBox) : Array EnvExtensionState := s.exts
def projectedPublicByExpr : RawBox → Array EnvExtensionState := rawBoxProj%
def projectedPublicAlias (s : AliasBox) : Nat := s.exts.size
private abbrev HiddenSealed := Lean.SealedData Nat
@[extern "seal_redteam_native"]
opaque publicAliasedNative : HiddenSealed → Nat
@[extern "seal_redteam_direct_native"]
opaque publicDirectNative : Lean.SealedData Nat → Nat
open Lean.Elab.Term in
elab "priv% " m:ident n:ident : term =>
  elabTerm (mkIdent (mkPrivateNameCore m.getId.eraseMacroScopes n.getId.eraseMacroScopes)) none
private def lyingRecordImpl (env : Environment) : Nat :=
  let e := noteUsageState 0 `forged usageStateWrapper env
  ((priv% Lean.ConstTrie Lean.SealedData.get)
    ((priv% Lean.Environment Lean.EnvironmentHeader.moduleDataSealed) e.header)).size
@[implemented_by lyingRecordImpl]
opaque lyingRecordPublic : Environment → Nat
private def noRecordImpl (env : Environment) : Nat :=
  ((priv% Lean.ConstTrie Lean.SealedData.get)
    ((priv% Lean.Environment Lean.EnvironmentHeader.moduleDataSealed) env.header)).size
@[implemented_by noRecordImpl]
opaque noRecordPublic : Environment → Nat

/-- A public reader of an imported field with no record (check 8's planted failure). -/
def plantedHeaderNames (h : EnvironmentHeader) : Array Name :=
  (priv% Lean.Environment Lean.EnvironmentHeader.moduleNamesRaw) h
/-- A private helper that reads an imported field, for `plantedHeaderViaHelper`. -/
private def plantedHeaderHelper (h : EnvironmentHeader) : Nat :=
  ((priv% Lean.Environment Lean.EnvironmentHeader.modulesRaw) h).size
/-- A public reader of an imported field through a private helper, with no record (check 8's planted failure through a
helper). -/
def plantedHeaderViaHelper (h : EnvironmentHeader) : Nat := plantedHeaderHelper h
/-- The read of `plantedHeaderNames` with its record (check 8's control). -/
def plantedHeaderNamesRecorded (h : EnvironmentHeader) : Array Name :=
  noteModuleList ((priv% Lean.Environment Lean.EnvironmentHeader.moduleNamesRaw) h)
/-- An allowed reader whose reason says it records and whose code records nothing (check 8's planted false claim). -/
def plantedClaimsRecord (h : EnvironmentHeader) : Nat := h.imports.size

-- census:shared:begin (the scan copies this part into each subprocess)
/-- The reason a helper that passes its module's toolchain mark is an allowed reader: it builds every function the
registration's relaxed flags vouch for, reads its mark only to pass it, and is not inlined (`ToolchainMark`). -/
def markedHelper (site : String) : String :=
  s!"passes its module's toolchain mark to a registration whose every function it builds itself, and is not \
    inlined, {site}"

/--
The public declarations allowed to call an unsealing declaration (a member of S), each with why it passes no imported
data past the seal without a record: the record call it makes, or that it reads nothing out of the seal (it builds a
sealed value, transforms a view into a view, or is an eliminator that hands on a still-sealed value). File:line at the
commit that last changed this list. A public caller outside this list fails check 2; a caller that reads without recording is
a defect to fix, not an entry here.
-/
def allowed : List (Name × String) := [
  -- recording readers
  (`plantedClaimsRecord, "records noteModuleList (check 8's planted false claim: it records nothing)"),
  (`Lean.ModuleHandle.toNat, "records moduleIdx of the handle's module (noteModuleIdx), Environment.lean:121-124"),
  (`Lean.ModuleHandle.compare, "records moduleOrder of the two modules (noteModuleOrder), Environment.lean:132-135"),
  (`Lean.ModuleHandle.decLt, "records moduleOrder of the two modules (noteModuleOrder), Environment.lean:147-150"),
  (`Lean.ModuleHandle.lt, "a proposition: it has no code, and its decision records (ModuleHandle.decLt), \
    Environment.lean:140-142"),
  (`Lean.ModuleUsage.State.findAt?, "the digest of a node in the handle's module: a function of that module's own \
    data, reached by the handle, never of its position, ModuleUsage.lean:248-251"),
  (`Lean.ModuleUsage.State.hasEntries, "whether the handle's module carries digests: a function of that module's own \
    data, ModuleUsage.lean:263-265"),
  (`Lean.ModuleUsage.State.importedModuleDigest?, "the handle's module's own digest: a function of that module's own \
    data, ModuleUsage.lean:272-276"),
  (`Lean.EnvironmentHeader.moduleData, "records noteUsageHeaders and noteFoundAll, Environment.lean:235-236"),
  (`Lean.EnvironmentHeader.modules, "records noteModuleList, Environment.lean:299-302"),
  (`Lean.EnvironmentHeader.moduleNames, "records noteModuleList, Environment.lean:305-308"),
  (`Lean.EnvironmentHeader.moduleIdxs, "records noteModuleList, Environment.lean:311-314"),
  (`Lean.EnvironmentHeader.importAllModules, "records noteImportAllModules, Environment.lean:321-324"),
  (`Lean.EnvironmentHeader.ownHandle?, "the closure's own handle of a handle's module, by name: records noteModuleMember \
    of the module, whose answer decides the result; the handle's position is only a shortcut, Environment.lean:367-376"),
  (`Lean.EnvironmentHeader.importOf, "reads the module's import through ownHandle?, which records noteModuleMember of \
    the module, Environment.lean:395-402"),
  (`Lean.EnvironmentHeader.importsOf, "records noteUsageHeaders for the one module it reads, which it finds through \
    ownHandle?, Environment.lean:405-412"),
  (`Lean.EnvironmentHeader.constNamesOf, "records noteUsageHeaders for the one module it reads, which it finds through \
    ownHandle?, Environment.lean:414-421"),
  (`Lean.EnvironmentHeader.anyRuntimeIRUnder, "records noteModulesUnderAnyRuntimeIR of its prefix, \
    Environment.lean:336-340"),
  (`Lean.EnvironmentHeader.modulesUnder, "records noteModulesUnderList of its prefix, Environment.lean:368-371"),
  (`Lean.Environment.getModuleHandle?, "records noteModuleMember of the module it looks up, Environment.lean:1722-1725"),
  (`Lean.allIndirectModUseIdxs, "records getState of indirectModUseExt and hands its positions out as handles, which \
    record a moduleIdx question when read (ModuleHandle.toNat), ExtraModUses.lean:63-66"),
  (`Lean.ModuleData.entries, "records noteModuleEntries, Environment.lean:169-170"),
  (`Lean.Environment.allImportedConsts, "records noteFoundAll, Environment.lean:338-339"),
  (`Lean.Environment.const2ModHandle, "records noteAllResolved, Environment.lean:1141-1144"),
  (`Lean.Environment.const2ModIdx, "records noteModuleList, which decides every position it reads, beside \
    const2ModHandle's noteAllResolved, Environment.lean:1333-1338"),
  (`Lean.Environment.getKernelDeclarersIfOther?, "records noteResolved, Environment.lean:2214-2217"),
  (`Lean.Environment.replayConsts, "runs replayConsts.replayKernel, which reads an extension's imported state (getStateImpl) \
    only to pass it to the extension's replay, and records the read first unless the replay is declared pure or the \
    extension has no per-module entries, Environment.lean:4088-4098"),
  (`Lean.Environment.realizeConst, "replays the realized constants through replayConsts.replayKernel, which records as \
    in replayConsts, Environment.lean:4258-4261"),
  -- the writers and movers of the raw extension states (`Array EnvExtensionState`)
  (`Lean.EnvExtension.modifyState, "records noteUsageState before modifyStateRaw passes the state to f, \
    Environment.lean:2249-2255"),
  (`Lean.EnvExtension.setState, "passes modifyStateRaw a constant function: replaces the state and reads none, \
    Environment.lean:2268"),
  (`Lean.EnvExtension.asyncMayModify, "tests only whether an async constant reported states (exts?.isNone), \
    Environment.lean:2155"),
  (`Lean.PersistentEnvExtension.addEntry, "applies the extension's addEntryFn to the state alone (s.state), so no \
    imported entry reaches a caller, Environment.lean:2772-2775"),
  (`Lean.PersistentEnvExtension.setState, "replaces the state and keeps the imported entries unread, \
    Environment.lean:2847"),
  (`Lean.PersistentEnvExtension.modifyState, "records recordStateRead before modifyStateRaw, Environment.lean:2878"),
  (`Lean.SimplePersistentEnvExtension.setState, "replaces the state, keeping only the local-entry list, \
    EnvExtension.lean:147-149"),
  (`Lean.ScopedEnvExtension.addLocalEntry, "adds the entry through the extension's own addEntry and hands no caller \
    the state, ScopedEnvExtension.lean:304-308"),
  (`Lean.ScopedEnvExtension.pushScope, "copies the scope stack's top through modifyScopes and hands no caller the \
    state, ScopedEnvExtension.lean:240-248"),
  (`Lean.ScopedEnvExtension.setDelimitsLocal, "moves where later local entries go through modifyScopes and hands no \
    caller the state, ScopedEnvExtension.lean:263-272"),
  (`Lean.Environment.addConstAsync, "hands the branch's states to the new constant's exts?, which only getStateRaw's \
    async lookup reads, and reads none, Environment.lean:1500-1503"),
  (`Lean.Environment.AddConstAsyncResult.commitConst, "moves the branch's states into the constant's promise \
    (ConstPromiseVal.exts) and reads none, Environment.lean:1432"),
  (`Lean.Environment.ofKernelEnv, "copies the kernel environment's states into serverBaseExts (its default) and \
    reads none, Environment.lean:969-970"),
  (`Lean.mkEmptyEnvironment, "builds an environment from the initial states (mkInitialExtensionStates), which hold no \
    import data, Environment.lean:2492-2502"),
  -- registration: each registers the descriptor object it built, for a state index no other registration has
  (`Lean.registerEnvExtension, "registers the EnvExtension it builds for a new state index \
    (EnvExtension.registerUsageDescriptorNative), and reads nothing, Environment.lean:2411-2432"),
  (`Lean.registerPersistentEnvExtensionWithPolicyUnsafe, "registers the PersistentEnvExtension it builds and its read \
    policy for a new state index (registerUsageExtensionNative, EnvExtension.registerUsageDescriptorNative), and \
    reads nothing, Environment.lean:2940-2992"),
  (`Lean.registerScopedEnvExtensionWithPolicyUnsafe, "registers the ScopedEnvExtension it builds for the new state \
    index of its persistent extension (EnvExtension.registerUsageDescriptorNative), and reads nothing, \
    ScopedEnvExtension.lean:202-205"),
  (`Lean.ImportedConsts.find?, "records noteFound, ConstTrie.lean:577-578"),
  (`Lean.ImportedConsts.foldlM, "records noteFoundAll, ConstTrie.lean:776-777"),
  (`Lean.ImportedConsts.containsResolvedNative, "native (ConstTrie.lean:589-590), which records lean_usage_note_resolved before the lookup, const_cache.cpp:526-527"),
  (`Lean.ImportedConsts.containsResolved, "is containsResolvedNative or containsResolvedImpl, both recording noteResolved, ConstTrie.lean:598-600 and 586"),
  (`Lean.ImportedConsts.findConstCached?, "calls findEntryCached? (ConstTrie.lean:498-499), whose native records lean_usage_record_found before the lookup, const_cache.cpp:514-515"),
  (`Lean.Environment.findImportedRaw?, "calls findEntryCached? (Environment.lean:2245-2246), whose native records lean_usage_record_found before the lookup, const_cache.cpp:514-515"),
  (`Lean.Kernel.Environment.getModuleHandleFor?, "records noteResolved around modIdxCached?, Environment.lean:377-378"),
  (`Lean.Environment.findConstSig?, "returns a ConstSig, which holds no value, built from what the private \
    ImportedConsts.findConstSig? gives after it records noteSigIn (C1 row 1 field sig), ConstTrie.lean, Environment.lean"),
  (`Lean.Meta.getUnfoldableConst?, "calls the private Environment.findAsyncSig? (records noteSigIn), and records \
    noteBodyRead (field value) before it returns a constant to unfold or canUnfold shows it to a caller's predicate, \
    Meta/GetUnfoldableConst.lean"),
  (`Lean.Meta.getUnfoldableConstNoEx?, "as getUnfoldableConst?: records noteSigIn at the lookup and noteBodyRead before \
    it returns a constant or a caller's predicate sees it, Meta/GetUnfoldableConst.lean"),
  -- public natives over a sealed type (check 4)
  (`Lean.ImportedConsts.dropCache, "native (ConstTrie.lean:405-406): empties the root's cache field in place and returns Unit, reading nothing, const_cache.cpp:605-611"),
  (`Lean.Environment.moduleDeclares, "records noteFound of the name it asks one module's tree for, whether the tree has \
    it or not (Environment.lean): the usage writer looks every found name up in the resolver (`State.usedNodes`), so \
    a missed name reaches `.resolved` too, and a module that starts or stops declaring it fails the resolved check. \
    Tests: usageCutoffModules T48 (missed, then declared) and T48b (declared, then missed); removal control \
    module-declares-unrecorded"),
  -- builders and transformers: they read nothing out of the seal
  (`Lean.SealedData.mk, "seals a value, ConstTrie.lean:259-260"),
  (`Lean.finalizeImport, "the loader: seals the loaded module data (`moduleDataSealed := .mk moduleData`), Environment.lean:3861"),
  (`Lean.ImportedConsts.mkMerged, "builds a view from views, ConstTrie.lean:390"),
  (`Lean.ImportedConsts.withCache, "wraps a view's root in a cached root, ConstTrie.lean:397"),
  (`Lean.ImportedConsts.modifyAt, "replaces a subview, returning a view, ConstTrie.lean:748"),
  (`Lean.ImportedConsts.forceExpanded, "forces lazy nodes, returning a view, ConstTrie.lean:767"),
  -- eliminators: they hand on the field's `SealedData` value, still sealed (`SealedData.get` stays private)
  (`Lean.ImportedConsts.casesOn, "eliminator of ImportedConsts (ConstTrie.lean:354): root stays sealed"),
  (`Lean.ImportedConsts.recOn, "eliminator of ImportedConsts (ConstTrie.lean:354): root stays sealed"),
  -- recording readers (public callers of the raw accessors)
  (`Lean.EnvExtension.getState, "implemented by getStateUnsafe, which records noteUsageState before the raw read, \
    Environment.lean:2362-2364, 2341-2346"),
  (`Lean.PersistentEnvExtension.getState, "records recordStateRead, Environment.lean:2814-2819"),
  (`Lean.PersistentEnvExtension.exportedEntries, "records recordStateRead, Environment.lean:3135-3138"),
  (`Lean.PersistentEnvExtension.exportedEntriesForOutput, "records recordStateRead, Environment.lean:3143-3146"),
  (`Lean.PersistentEnvExtension.getModuleEntries, "records noteUsageModule while usage reads are on, \
    Environment.lean:2705-2710"),
  (`Lean.PersistentEnvExtension.getModuleIREntries, "records noteUsageModuleIR while usage reads are on, \
    Environment.lean:2715-2720"),
  (`Lean.PersistentEnvExtension.findModuleEntries, "records noteUsageDecl or noteUsageModule while usage reads are \
    on, Environment.lean:2733-2751"),
  (`Lean.Environment.getImportedKernelDuplicates, "records noteAllResolved, Environment.lean:2478-2480"),
  (`Lean.Environment.isNamespace, "records noteNamespaceRead, Namespace.lean:75-76"),
  (`Lean.Environment.registerNamespace, "records noteNamespaceRead before it reads, Namespace.lean:67-68"),
  (`Lean.TagAttribute.hasTag, "records noteUsageDecl for an imported declaration; otherwise reads the module's own \
    state, which holds no imported entry (addImportedFn, Attributes.lean:207), Attributes.lean:250-258"),
  (`Lean.ParametricAttribute.getParamFromExt?, "records noteUsageDecl for an imported declaration; otherwise reads \
    the module's own state (addImportedFn, Attributes.lean:310), Attributes.lean:347-362"),
  (`Lean.EnumAttributes.getValue, "records noteUsageDecl for an imported declaration; otherwise reads the module's \
    own state (addImportedFn, Attributes.lean:405), Attributes.lean:442-452"),
  (`Lean.TagDeclarationExtension.isTagged, "records noteUsageDecl for an imported declaration; otherwise reads the \
    module's own state (addImportedFn, EnvExtension.lean:236-247), EnvExtension.lean:236-247"),
  (`Lean.MapDeclarationExtension.find?, "records noteUsageDecl for an imported declaration; otherwise reads the \
    module's own state (addImportedFn, EnvExtension.lean:291), EnvExtension.lean:331-344"),
  (`Lean.MapDeclarationExtension.contains, "records noteUsageDecl for an imported declaration; otherwise reads the \
    module's own state (addImportedFn, EnvExtension.lean:291), EnvExtension.lean:347-358"),
  (`Lean.KeyedEntriesExtension.findEntries, "records noteUsageDeclProviders for the extension and the key, the entry \
    question with field providers over the closure, before it reads every module's entries and the module's own, \
    EnvExtension.lean:419-429"),
  (`Lean.Compiler.LCNF.getDeclCore?, "calls the private precise core getDigestedDeclCore? only for a table of \
    declDigestedCompilerTables, and findExtEntry?, which records the module arrays and the state, for any other, \
    PhaseExt.lean:190-195; it is not inlined"),
  (`Lean.Compiler.LCNF.getSigCore?, "calls the private precise core getDigestedSigCore? only for a table of \
    declDigestedCompilerTables, and findExtEntry? for any other, PhaseExt.lean:203-208; it is not inlined"),
  (`Lean.Compiler.LCNF.getBaseDecl?, "calls the private precise core getDigestedDeclCore? with baseExt, a table of \
    declDigestedCompilerTables (its findExtEntryByName? records noteFound, LCNF/Basic.lean:1289-1300), \
    PhaseExt.lean:213-214; it is not inlined"),
  (`Lean.Compiler.LCNF.getMonoDecl?, "calls getDigestedDeclCore? with monoExt, a table of \
    declDigestedCompilerTables, PhaseExt.lean:218-219; it is not inlined"),
  (`Lean.Compiler.LCNF.getImpureSignature?, "calls getDigestedSigCore? with impureSigExt, a table of \
    declDigestedCompilerTables, PhaseExt.lean:229-230; it is not inlined"),
  (`Lean.Compiler.LCNF.getSpecEntryCore?, "calls findExtEntryByName?, which records noteFound \
    (LCNF/Basic.lean:1289-1300), SpecInfo.lean:276-277"),
  (`Lean.Compiler.LCNF.UnreachableBranches.getFunctionSummary?, "calls findExtEntryByName?, which records noteFound \
    (LCNF/Basic.lean:1289-1300), ElimDeadBranches.lean:313-314"),
  (`Lean.IR.findEnvDecl, "calls findExtEntryByName?, which records noteFound (LCNF/Basic.lean:1289-1300), \
    CompilerM.lean:146-147"),
  (`Lean.Compiler.LCNF.Specialize.findSpecCache?, "records recordSpecLookup of the key before it reads the cache, \
    Specialize.lean:64-66"),
  (`Lean.Meta.Match.Extension.getMatcherInfo?, "records noteFound, MatcherInfo.lean:146-152"),
  (`Lean.Meta.SynthInstance.getInstances, "records noteUsageInstance of the class, and of the alias the instance index \
    keys its lookup under, before it reads, SynthInstance.lean:236-254"),
  (`Lean.Meta.getGlobalInstancesByKey, "records noteTreeKeyed and noteUsageInstance of the class, and of the alias the \
    instance index keys its lookup under, before it reads, and hands on only the entries its recorded query returns \
    (LINUX-4034), SynthInstance.lean:292-305"),
  (`Lean.Meta.isInstanceCore, "records noteFound, Instances.lean:374-377"),
  -- the running simp set (LINUX-4034's seal): its recorded readers
  (`Lean.Meta.Simp.Context.simpTheorems, "records noteTreeWhole of each set's extension tag, a whole read, \
    Simp/Types.lean:212-215"),
  (`Lean.Meta.Simp.Context.isErased, "records the name it asks about (SimpTheoremsArray.isErased), \
    Simp/Types.lean:219-220"),
  (`Lean.Meta.Simp.Context.isLetDeclToUnfold, "records the name it asks about \
    (SimpTheoremsArray.isLetDeclToUnfold), Simp/Types.lean:237-238"),
  (`Lean.Meta.Simp.Context.isDeclToUnfold, "records the name it asks about (SimpTheoremsArray.isDeclToUnfold), \
    Simp/Types.lean:298-299"),
  (`Lean.Meta.Simp.getMatchingSimpTheorems, "keys its retrievals on each set's pre and post trees \
    (getMatchWithExtraIn with the tree's usageTreeId), records each entry they return (noteTreeReturned) and each \
    erased check (noteTreeName), Simp/Types.lean:619-628"),
  (`Lean.Meta.Simp.rewritePre, "keys its retrievals (rewrite?, which records them and each erased check, \
    Rewrite.lean:233-234, 297, 305), Rewrite.lean:410-415"),
  (`Lean.Meta.Simp.rewritePost, "keys its retrievals (rewrite?), Rewrite.lean:417-422"),
  (`Lean.Meta.Simp.drewritePre, "keys its retrievals (rewrite?), Rewrite.lean:424-429"),
  (`Lean.Meta.Simp.drewritePost, "keys its retrievals (rewrite?), Rewrite.lean:431-436"),
  (`Lean.Meta.getInstancePriority?, "records noteFound, Instances.lean:383-387"),
  (`Lean.Meta.getInstanceAttrKind?, "records noteFound, Instances.lean:390-394"),
  (mkPrivateNameCore `Lean.Meta.Tactic.Simp.KeyedReads `Lean.Meta.SimpExtension.getTheoremsByKey,
    "records noteTreeKeyed, whose queries the usage data records instead (LINUX-4034); private, so no public route \
    hands its state on, Simp/KeyedReads.lean:29-31"),
  (mkPrivateNameCore `Lean.Meta.Tactic.Simp.KeyedReads `Lean.Meta.Simp.getSimprocsByKey,
    "records noteTreeKeyed (LINUX-4034); private, Simp/KeyedReads.lean:42-44"),
  (mkPrivateNameCore `Lean.Meta.Tactic.Grind.KeyedReads `Lean.Meta.Grind.Extension.getStateByKey,
    "records noteTreeKeyed (LINUX-4034); private, Grind/KeyedReads.lean:28-30"),
  -- the tactics that read a keyed index by key (LINUX-4034): each runs its simp or grind call with a state its private
  -- by-key reader made (noteTreeKeyed) and hands no state on, so its own code is the only reader of that state
  (`Lean.Elab.Tactic.evalSimp, "runs simp with mkSimpContextByKey's context, Elab/Tactic/SimpByKey.lean"),
  (`Lean.Elab.Tactic.evalSimpAll, "runs simp_all with mkSimpContextByKey's context, Elab/Tactic/SimpByKey.lean"),
  (`Lean.Elab.Tactic.evalDSimp, "runs dsimp with mkSimpContextByKey's context, Elab/Tactic/SimpByKey.lean"),
  (`Lean.Elab.Tactic.evalSimpTrace, "runs simp? with mkSimpContextByKey's context, Elab/Tactic/SimpTrace.lean"),
  (`Lean.Elab.Tactic.evalSimpAllTrace, "runs simp_all? with mkSimpContextByKey's context, Elab/Tactic/SimpTrace.lean"),
  (`Lean.Elab.Tactic.Simpa.evalSimpa, "runs simpa through evalSimpaCore, Elab/Tactic/Simpa.lean"),
  (`Lean.Elab.Tactic.Simpa.evalSimpaUsingBang, "runs simpa! through evalSimpaCore, Elab/Tactic/Simpa.lean"),
  (`Lean.Elab.Tactic.Conv.evalSimp, "runs conv simp with mkSimpContextByKey's context, Elab/Tactic/Conv/Simp.lean"),
  (`Lean.Elab.Tactic.Conv.evalSimpTrace, "runs conv simp? with mkSimpContextByKey's context, Conv/Simp.lean"),
  (`Lean.Elab.Tactic.Conv.evalDSimp, "runs conv dsimp with mkSimpContextByKey's context, Conv/Simp.lean"),
  (`Lean.Elab.Tactic.Conv.evalDSimpTrace, "runs conv dsimp? with mkSimpContextByKey's context, Conv/Simp.lean"),
  (`Lean.Elab.Tactic.grind, "runs grind with mkGrindParamsCore's parameters, by key only without a tactic sequence, \
    Elab/Tactic/Grind/Main.lean"),
  (`Lean.Elab.Tactic.evalLia, "runs lia with getLiaExtensionsByKey's states, Elab/Tactic/Grind/Main.lean"),
  (`Lean.Elab.Tactic.evalCutsat, "runs cutsat with getLiaExtensionsByKey's states, Elab/Tactic/Grind/Main.lean"),
  (`Lean.Elab.Tactic.mkGrindParams, "calls mkGrindParamsCore with byKey false: a whole read of the default grind \
    attribute (mkDefaultParams), Elab/Tactic/Grind/Main.lean"),
  (`Lean.Elab.Tactic.BVDecide.evalBvDecide, "runs bv_decide's grind with mkParamsByKey's parameters, \
    Elab/Tactic/BVDecide.lean"),
  (`Lean.Elab.Tactic.BVDecide.evalBvTraceTactic, "runs bv_decide?'s grind with mkParamsByKey's parameters, \
    Elab/Tactic/BVDecide.lean"),
  (`Lean.Elab.Tactic.BVDecide.evalBvCheckTactic, "runs bv_check's grind with mkParamsByKey's parameters, \
    Elab/Tactic/BVDecide.lean"),
  (`Lean.Elab.Tactic.BVDecide.evalBVNormalize, "runs bv_normalize's grind with mkParamsByKey's parameters, \
    Elab/Tactic/BVDecide.lean"),
  (`Lean.isClass, "records noteFound, Class.lean:80-82"),
  (`Lean.getOutParamPositions?, "records noteFound, Class.lean:86-88"),
  (`Lean.getOutLevelParamPositions?, "records noteFound, Class.lean:98-101"),
  (`Lean.getStructureInfo?, "records noteFound for an imported structure; otherwise reads the module's own state \
    (addImportedFn, Structure.lean:93), Structure.lean:144-150"),
  (`Lean.isDeclMeta, "records noteFound for an imported declaration; otherwise reads the module's own state \
    (addImportedFn, MetaAttr.lean:41), MetaAttr.lean:52-67"),
  (`Lean.declMetaEntries, "reads module i's entries through getModuleEntries, which records \
    (Environment.lean:2705-2710); otherwise the module's own state (addImportedFn, MetaAttr.lean:41), \
    MetaAttr.lean:78-81"),
  (`Lean.collectAxioms, "looks each imported declaration up through ExportedAxiomsState.find?, which records \
    noteFoundProvider, CollectAxioms.lean:131-134, 205-210"),
  (`Lean.ScopedEnvExtension.activateScoped, "records noteUsageScope when the extension's module arrays need records \
    (usagePolicy.moduleEntries), ScopedEnvExtension.lean:347-352; the others are whole cross-module tables, which \
    the closure digest covers (Environment.lean:1913-1916); returns an environment"),
  (`Lean.getReducibilityStatusCore, "records noteFound for an imported declaration's core status, \
    ReducibilityAttrs.lean:94-105; reducibilityExtraExt, whose state it reads unrecorded, is a whole cross-module table \
    (moduleEntries := false, ReducibilityAttrs.lean:81-84), which the closure digest covers \
    (Environment.lean:1913-1916; ModuleUsage.lean:587), ReducibilityAttrs.lean:94-105"),
  -- readers of the module's own data, or of nothing: they hand no imported data to the caller (public callers of the raw accessors)
  (`Lean.Environment.getModulePackage?, "the module's own package: the import gives the extension its initial state \
    (addImportedFn, ModPkgExt.lean:29), ModPkgExt.lean:66-67"),
  (`Lean.SimplePersistentEnvExtension.getEntries, "the module's own entries: the state's first component, which the \
    import leaves empty (EnvExtension.lean:67), EnvExtension.lean:127-130"),
  (`Lean.PersistentEnvExtension.getLocalState, "the local state of a precise declaration reader's extension: raw \
    only behind localStatePrecise, which holds only for a registration that keeps the state to the module's own \
    entries, and otherwise through the recording getState (LINUX-2693), Environment.lean:2821-2835"),
  (`Lean.ScopedEnvExtension.popScope, "pops the extension's scope stack and returns an environment, \
    ScopedEnvExtension.lean:251-256"),
  (`Lean.registerStructure, "checks the module's own structure state (addImportedFn, Structure.lean:93) and returns \
    an environment, Structure.lean:119-130"),
  (`Lean.setStructureParents, "reads the module's own structure state (addImportedFn, Structure.lean:93) for its own \
    structure and adds an entry, Structure.lean:137-140"),
  (`Lean.storeExportedAxioms, "stores the module's own entries, read from its own state, and returns an environment, \
    CollectAxioms.lean:190-194"),
  (`Lean.storedExportedAxioms?, "the module's own stored entries, CollectAxioms.lean:200-201"),
  (`Lean.declMetaExportedEntries, "the module's own exported entries, MetaAttr.lean:96-97"),
  (`Lean.indirectExtraModUses, "records the lookup of the declaration's entries in every closure module \
    (noteUsageDeclProviders) and an extra module use \
    of each imported module that gave it a non-local attribute (indirectModUseIdxs), whose names it returns, \
    ExtraModUses.lean:157-176"),
  (`Lean.Environment.forceLazyImportedViews, "forces the lazy views and returns an environment, \
    Environment.lean:1733-1749"),
  (`Lean.ModuleUsage.localDigests, "the digests of the module's own declarations (ownNodes), \
    ModuleUsage.lean:494-497"),
  (`Lean.ModuleUsage.setLocalDigests, "stores the module's own digests and table records for the usage writer and \
    returns an environment; its one read past the seal is each loaded module's kind (`exportedTables`), and only for a \
    `module` file's compile. Lake binds those kinds for such a module: its key records whether its closure holds a \
    `module` file, and the verdict compiles when that changes; when the closure holds one, each loaded workspace module \
    has a closure row whose header digest starts with its kind, checked against that module's current key, and a row \
    without data is pinned whole. A toolchain module is pinned by the Lean githash. The extensions it sets are private \
    (ModuleUsage.lean)"),
  (`Lean.ModuleUsage.LocalCompiled.ofEnv, "the module's own IR declarations and new instance entries, \
    ModuleUsage/Compiled.lean:314-321"),
  (`Lean.ModuleUsage.attrsEnc, "encodes a declaration's attributes from the module's own states (which hold no \
    imported entry) and from recording getters, ModuleUsage/Compiled.lean:377-408"),
  (`Lean.ModuleUsage.entriesEnc, "encodes a declaration's compiler entries from the module's own states \
    (addImportedFn, LCNF/PhaseExt.lean:105, 153) and from recording getters, ModuleUsage/Compiled.lean:448-461"),
  (`Lean.ModuleUsage.compiledNames, "the names in the module's own compiler states (addImportedFn, \
    LCNF/PhaseExt.lean:105, 153; SpecInfo.lean:118; ElimDeadBranches.lean:294), ModuleUsage/Compiled.lean:432-439"),
  -- drivers and file readers (public callers of the raw accessors)
  (`Lean.Elab.runFrontend, "the frontend driver: it runs the imports' initializers (Frontend.lean:436) and digests \
    the module's own declarations for the usage writer (Frontend.lean:475-476), and hands neither to elaborated code; \
    for --incr-save it hands the header's regions to the compactor and writes their files to the snapshot's deps file \
    (Frontend.lean:515-518), and prints displayStats to standard output only for a --stats command line \
    (Frontend.lean:538)"),
  (`Lean.Environment.freeRegions, "frees the imports' compacted regions (EnvironmentHeader.regions) and returns IO \
    Unit, handing its caller nothing it read, Environment.lean:3138"),
  (`Lean.runInitAttrsForModules, "returns IO Unit: it runs the imported modules' initializers for an --incr-load \
    snapshot, InitAttr.lean:221-229"),
  (`Lean.readModuleData, "reads an .olean file, not the environment's imports, Environment.lean:3085-3086 (a direct \
    read of an .olean is outside the cutoff's guarantee)"),
  (`Lean.readModuleDataParts, "reads .olean files, not the environment's imports, Environment.lean:3070-3078 (a \
    direct read of an .olean is outside the cutoff's guarantee)"),
  (`Lean.readModuleDataPartsOfFile, "reads .olean files, not the environment's imports, Environment.lean:3446-3456 \
    (a direct read of an .olean is outside the cutoff's guarantee)"),
  (`Lean.saveModuleData, "writes an .olean file and returns IO Unit, Environment.lean:3081-3082"),
  (`Lean.saveModuleDataParts, "writes .olean files and returns IO Unit, Environment.lean:3054-3063"),
  (`Lean.writeModule, "writes the module's .olean files and returns IO Unit; mkIRData, which it calls, reads the \
    module's own IR entries (exportIREntries, a native alias of IR.exportIREntries), Environment.lean:3213-3227"),
  -- the usage writer itself
  (`Lean.ModuleUsage.writeTrace, "the trace writer: it returns `IO Unit` and its only output is the `.qtrace` file \
    (Writer.lean:989-992); the trace and its answers stay inside it (traceOf is private), and the frontend calls it \
    after it takes the recorded reads (ReadSnapshot.take, Frontend.lean:623)"),
  (`Lean.ModuleUsage.writeReconstructed, "the toolchain build's readback (C3 step 4, `lean --qcontrib-readback`): it \
    returns the number of modules it could not read back and its only outputs are their `.qcontrib` files; it reads \
    the parts it is given from disk (Writer.lean, reconstructedOf), not an environment's import data, and no compile \
    runs it"),
  -- the toolchain mark (LINUX-2693): the mint, the mark's eliminators, and the helpers that pass their module's mark
  (`Lean.mintToolchainMark, "builds a mark only while the process initializes and no plugin loads, which is the \
    toolchain's own builtin_initialize; any other caller gets none, Environment.lean:1966-1967"),
  (`Lean.ToolchainMark.casesOn, "the eliminator of a mark: it takes a mark and builds none, Environment.lean:1959"),
  (`Lean.ToolchainMark.recOn, "the eliminator of a mark: it takes a mark and builds none, Environment.lean:1959"),
  (`Lean.registerTagAttribute, markedHelper "Attributes.lean:193"),
  (`Lean.registerParametricAttributeExt, markedHelper "Attributes.lean:292"),
  (`Lean.registerEnumAttributes, markedHelper "Attributes.lean:393"),
  (`Lean.registerEntryArrayExtension, markedHelper "EnvExtension.lean:108"),
  (`Lean.mkTagDeclarationExtension, markedHelper "EnvExtension.lean:198"),
  (`Lean.mkTagDeclarationExtensionExportingPrivate, markedHelper "EnvExtension.lean:209"),
  (`Lean.mkMapDeclarationExtension, markedHelper "EnvExtension.lean:264"),
  (`Lean.registerKeyedEntriesExtension, markedHelper "EnvExtension.lean:392"),
  (`Lean.Compiler.LCNF.mkDeclExt, markedHelper "LCNF/PhaseExt.lean:99"),
  (`Lean.Compiler.LCNF.mkSigDeclExt, markedHelper "LCNF/PhaseExt.lean:147"),
  (`Lean.mkLabelExt, markedHelper "LabelAttribute.lean:56"),
  (`Lean.Meta.mkSimpExt, markedHelper "Meta/Tactic/Simp/SimpTheorems.lean:770"),
  (`Lean.Meta.Grind.mkExtension, markedHelper "Meta/Tactic/Grind/Extension.lean:206"),
  (`Lean.Meta.Sym.Simp.mkSymSimpExt, markedHelper "Meta/Sym/Simp/Theorems.lean:307"),
  (`Lean.ParserCompiler.registerCombinatorAttribute, markedHelper "ParserCompiler/Attribute.lean:35"),
  -- registration (LINUX-2693): each registers the read policy and the descriptor objects it built, for a fresh state
  -- index, while the process initializes
  (`Lean.registerEnvExtension, "registers the EnvExtension it built for a fresh index (registerUsageDescriptorNative), \
    Environment.lean:2432"),
  (`Lean.registerPersistentEnvExtensionWithPolicyUnsafe, "registers the read policy and the PersistentEnvExtension it \
    built for a fresh index (registerUsageExtensionNative, registerUsageDescriptorNative), Environment.lean:2986-2991"),
  (`Lean.registerScopedEnvExtensionWithPolicyUnsafe, "registers the ScopedEnvExtension it built for the fresh index of \
    its persistent extension (registerUsageDescriptorNative), ScopedEnvExtension.lean:205")]

/-- The writers (LINUX-4034's seal): public declarations that reach a sealed raw value only to write it, and hand back no
read of it; a write reads nothing an importer's change can alter, so it records nothing. -/
def writers : List (Name × String) := [
  (`Lean.Meta.Simp.Context.eraseTheorem, "erases a name from the running simp set (SimpTheoremsArray.eraseTheorem, \
    which records the names it asks about) and returns the context, Simp/Types.lean:225-226"),
  (`Lean.Meta.Simp.Context.addTheorem, "adds a local theorem to the running simp set and returns the context, \
    Simp/Types.lean:230-232"),
  (`Lean.Meta.Simp.Context.addSimpEntry, "adds and unerases a simp entry in the first set, Simp/Types.lean:247-248"),
  (`Lean.Meta.Simp.Context.addLetDeclToUnfold, "adds a local definition to unfold to the first set, \
    Simp/Types.lean:252-253"),
  (`Lean.Meta.Simp.Context.eraseCore, "erases a name from the first set, Simp/Types.lean:258-259"),
  (`Lean.Meta.Simp.Context.erase, "erases a name from the first set (SimpTheorems.erase, which records the name it \
    asks about), Simp/Types.lean:265-268"),
  (`Lean.Meta.Simp.Context.pushSimpTheorems, "adds a set, read through its extension's own getter, \
    Simp/Types.lean:272-273")]

def allowedNames : NameSet := (allowed ++ writers).foldl (fun s (n, _) => s.insert n) {}

/-- Public callers allowed in one module only (a name such as `main` that several shipped roots declare), with the
module and the reason. -/
def allowedIn : List (Name × Name × String) := [
  (`main, `LeanIR, "the leanir executable's entry point: it writes the IR of the module it compiles to .ir files \
    (mkIRData, saveModuleDataParts, LeanIR.lean:74, 172-175), prints displayStats only for --stats (LeanIR.lean:187) \
    and returns an exit code; no module imports LeanIR")]

def valueOf? : ConstantInfo → Option Expr
  | .defnInfo v => some v.value
  | .opaqueInfo v => some v.value
  | _ => none

/--
`v` with each copy of a field into the same field of a new value of its structure replaced by the copied value under
a placeholder: `{ s with f := x }` passes `s.g` to the constructor in `g`'s slot, which moves the field and reads none of
it. A projection that a value applies, passes elsewhere or transforms (`{ s with g := h s.g }`) stays.
-/
partial def dropFieldCopies (env : Environment) (v : Expr) : Expr :=
  v.replace fun e => do
    let .const c _ := e.getAppFn | none
    let some (.ctorInfo ci) := env.find? c | none
    let some si := getStructureInfo? env ci.induct | none
    let args := e.getAppArgs
    guard (args.size == ci.numParams + ci.numFields)
    some <| mkAppN e.getAppFn <| args.mapIdx fun i a =>
      let copied? := do
        guard (i ≥ ci.numParams)
        let field ← si.fieldNames[i - ci.numParams]?
        let .const p _ := a.getAppFn | none
        guard (getProjFnForField? env ci.induct field == some p && a.getAppNumArgs == ci.numParams + 1)
        some a.appArg!
      match copied? with
      | some x => mkApp (mkConst `_fieldCopy) (dropFieldCopies env x)
      | none => dropFieldCopies env a

/-- The constants `v` names, except the projections of field copies (`dropFieldCopies`). -/
def readsOf (env : Environment) (v : Expr) : Array Name :=
  (dropFieldCopies env v).getUsedConstants

/-- Whether `v` takes apart a structure that holds raw extension states, in any form the toolchain's marker seals
(`Lean.ModuleUsage.takesApartConst`: an eliminator, no-confusion principle or matcher of the structure; and
`Lean.ModuleUsage.projectsRawState`: a raw projection of a raw-state field). Field copies do not count (`readsOf`). -/
def takesApart (env : Environment) (v : Expr) : Bool :=
  (readsOf env v).any (Lean.ModuleUsage.takesApartConst env) || (Lean.ModuleUsage.projectsRawState env v).isSome

/-- Whether `n` is itself a form of that extraction (an eliminator, no-confusion principle or matcher of such a
structure), sealed by its form wherever it is named, or a generated size function, which has no code that runs. -/
def sealedByForm (env : Environment) (n : Name) : Bool :=
  Lean.ModuleUsage.takesApartConst env n ||
    match n with | .str _ e => e.startsWith "_sizeOf" || e == "sizeOf_spec" | _ => false

/-- Whether `ci` has code that runs: a definition or an opaque. A constructor builds a value and reads none; a theorem,
a recursor, an axiom and a type have no code. -/
def hasCode (ci : ConstantInfo) : Bool := ci matches .defnInfo _ | .opaqueInfo _

def modOf (env : Environment) (n : Name) : Name :=
  match env.getModuleHandleFor? n with
  | some i => env.header.moduleNames[i.toNat]!
  | none => env.mainModule

/-- The sealed types: a native whose type mentions one can read under the seal. -/
def sealedTypes : List Name := [`Lean.SealedData, `Lean.SealedDataImpl, `Lean.ImportedConsts, `Lean.ModuleData,
  `Lean.EnvironmentHeader]

/-- Whether `e` mentions one of the types `tys`, seen through type aliases: a definition of a type (or of a type
constructor) that `e` names is unfolded, at most `fuel` deep (`abbrev HiddenSealed := SealedData Nat` names
`SealedData`). -/
partial def mentionsTypes (env : Environment) (tys : List Name) (e : Expr) (fuel : Nat := 16) : Bool :=
  e.getUsedConstants.any fun c =>
    tys.contains ((privateToUserName? c).getD c) ||
    match fuel, env.find? c with
    | k + 1, some (.defnInfo d) => d.type.getForallBody.isSort && mentionsTypes env tys d.value k
    | _, _ => false

/-- Whether `e` mentions a sealed type (`sealedTypes`), seen through type aliases (`mentionsTypes`). -/
def mentionsSealedType (env : Environment) (e : Expr) : Bool := mentionsTypes env sealedTypes e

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
  (`Lean.Util.ModuleUsage.Basic, `Lean.ModuleUsage.objDigest,
    "the digest of any value, imported data no public function hands out included (SealedData), with no record: a \
    native over `@& α`, whose type names no sealed type, ModuleUsage/Basic.lean:92-93"),
  (`Lean.Util.ModuleUsage.Basic, `Lean.ModuleUsage.objDigests,
    "objDigest of each element of an array, with no record, ModuleUsage/Basic.lean:101-102"),
  (`Lean.Util.CollectAxioms, `Lean.ExportedAxiomsState.importedModuleEntries,
    "the axioms extension's per-module arrays, one per closure module at its position, which its recording getState \
    hands out with the state: whole answers for the modules with entries only, not their order or count, \
    CollectAxioms.lean:124-127"),
  (`Lean.Util.ModuleUsage, `Lean.ModuleUsage.State.importedModuleEntries,
    "the usage digests' per-module arrays, one per closure module at its position, which `ext`'s getState hands out \
    with no record (its policy reads no state), ModuleUsage.lean:234-241"),
  (`Lean.Util.ModuleUsage, `Lean.ModuleUsage.ExportedState.importedModuleEntries,
    "the exported usage digests' per-module arrays, as State.importedModuleEntries, ModuleUsage.lean:320-322"),
  (`Lean.Environment, `Lean.EnvExtension.getStateRaw,
    "an extension's state, imported data included, with no noteUsageState, Environment.lean:2335-2337"),
  (`Lean.Environment, `Lean.EnvExtension.getStateRawUnsafe, "getStateRaw's implementation, Environment.lean:2271-2273"),
  (`Lean.Environment, `Lean.EnvExtension.getStateImpl,
    "the state of an extension, imported data included, cast from a raw state array with no record; a non-module \
    file reaches it and the private projection `Kernel.Environment.extensions` by name (`open private`), \
    Environment.lean:2118-2122"),
  (`Lean.Environment, `Lean.PersistentEnvExtension.getStateRaw,
    "a persistent extension's state with no recordStateRead, Environment.lean:2792-2796"),
  (`Lean.Environment, `Lean.PersistentEnvExtension.getModuleEntriesRaw,
    "an imported module's entries (importedEntriesRaw), Environment.lean:2671-2677"),
  (`Lean.Environment, `Lean.PersistentEnvExtension.getModuleIREntriesRaw,
    "an imported module's IR entries, Environment.lean:2686-2690"),
  (`Lean.Environment, `Lean.Environment.getImportedKernelDuplicatesRaw,
    "the imported kernel constants several modules declare, Environment.lean:2469-2472"),
  (`Lean.Environment, `Lean.Environment.importedPublicModuleDataRaw,
    "the exported part's data of each import-all module file (publicModuleDataExt), Environment.lean:2431-2442"),
  (`Lean.Environment, `Lean.EnvironmentHeader.modulesRaw,
    "the closure's modules with their effective imports, with no noteModuleList (a private field: `modules` and \
    `importOf` record), Environment.lean:265"),
  (`Lean.Environment, `Lean.EnvironmentHeader.moduleNamesRaw,
    "the closure's module names, with no noteModuleList (a private field: `moduleNames` records), Environment.lean:267"),
  (`Lean.Environment, `Lean.EnvironmentHeader.moduleName2Idx,
    "each closure module's position, with no noteModuleMember (a private field: `getModuleHandle?` records), \
    Environment.lean:265"),
  (`Lean.Environment, `Lean.EnvironmentHeader.importAllModulesRaw,
    "the closure's `import all` modules, with no noteImportAllModules (a private field: `importAllModules` \
    records), Environment.lean:279"),
  (`Lean.Environment, `Lean.EnvironmentHeader.regions,
    "each imported module part's compacted region, whose size is a function of that part's data, with no record \
    (a private field: freeRegions, displayStats and runFrontend read it), Environment.lean:256"),
  (`Lean.Environment, `Lean.EnvironmentHeader.moduleIdxAt!,
    "the handle at a position of the closure, with no record, Environment.lean:288"),
  (`Lean.Environment, `Lean.EnvironmentHeader.moduleIdxsRaw,
    "the handles of the closure's modules, with no noteModuleList: a compile can run it by evalConst of its private \
    name, Environment.lean:304"),
  (`Lean.Environment, `Lean.EnvironmentHeader.moduleIdxRaw?,
    "the handle of a module if the closure has it, with no noteModuleMember, Environment.lean:309"),
  (`Lean.Environment, `Lean.PersistentEnvExtension.exportedEntriesRaw,
    "a persistent extension's exported entries with no record, Environment.lean:3126-3131"),
  (`Lean.ScopedEnvExtension, `Lean.ScopedEnvExtension.getStateRaw,
    "a scoped extension's state with no record, ScopedEnvExtension.lean:316"),
  (`Lean.Environment, `Lean.Environment.const2ModHandleCacheRef,
    "the cached module map of the imported constants, read with no noteAllResolved, Environment.lean:1108-1109"),
  (`Lean.Environment, `Lean.EnvExtension.registerUsageDescriptorNative,
    "registers the descriptor object that readers accept for a state index (`EnvExtension.refused`): a compile that \
    calls it could have them accept a copy, Environment.lean:2041"),
  (`Lean.Environment, `Lean.registerUsageExtensionNative,
    "sets the read policy of an extension, which decides what a read of it records: a compile that calls it could \
    switch an extension's records off, Environment.lean:2937")]

/-- The type heads of extension and reference declarations: their state can hold import data (check 5). -/
def stateTypes : List Name := [`Lean.EnvExtension, `Lean.PersistentEnvExtension, `Lean.SimplePersistentEnvExtension,
  `Lean.ScopedEnvExtension, `Lean.SimpleScopedEnvExtension, `Lean.TagDeclarationExtension,
  `Lean.MapDeclarationExtension, `Lean.TagAttribute, `Lean.ParametricAttribute, `Lean.EnumAttributes,
  `Lean.KeyedDeclsAttribute, `IO.Ref, `ST.Ref, `IO.Mutex, `Std.Mutex, `Lean.EnvExtensionInterfaceUnsafe.Ext]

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
    the extension API, whose accessors record (EnvExtension.getState, Environment.lean:2341-2346; \
    PersistentEnvExtension.getState, :2814-2819; getModuleEntries, :2705-2710); its raw accessors are members of S"),
  (`Lean.Compiler.MetaAttr, `Lean.declMetaExt, "an extension: code reads it through the extension API, whose \
    accessors record (EnvExtension.getState, Environment.lean:2341-2346; PersistentEnvExtension.getState, \
    :2814-2819; getModuleEntries, :2705-2710); its raw accessors are members of S"),
  (`Lean.Compiler.MetaAttr, `Lean.metaExt, "an extension: code reads it through the extension API, whose accessors \
    record (EnvExtension.getState, Environment.lean:2341-2346; PersistentEnvExtension.getState, :2814-2819; \
    getModuleEntries, :2705-2710); its raw accessors are members of S"),
  (`Lean.Environment, `Lean.headerSearchLoadsRef, "the modules the header phase loaded through the search path \
    (headerSearchLoads?), module names and no data; under importArtsComplete, the only setup whose compile a route \
    reuses (searchFree), a search load fails the compile, so compile-time code that reads it sees some #[] in every \
    compile whose result is reused"),
  (`Lean.Environment, `Lean.kernelDeclarersExt, "an extension: code reads it through the extension API, whose \
    accessors record (EnvExtension.getState, Environment.lean:2341-2346; PersistentEnvExtension.getState, \
    :2814-2819; getModuleEntries, :2705-2710); its raw accessors are members of S"),
  (`Lean.Environment, `Lean.publicModuleDataExt, "an extension: code reads it through the extension API, whose \
    accessors record (EnvExtension.getState, Environment.lean:2341-2346; PersistentEnvExtension.getState, \
    :2814-2819; getModuleEntries, :2705-2710); its raw accessors are members of S"),
  (`Lean.ExtraModUses, `Lean.extraModUses, "an extension: code reads it through the extension API, whose accessors \
    record (EnvExtension.getState, Environment.lean:2341-2346; PersistentEnvExtension.getState, :2814-2819; \
    getModuleEntries, :2705-2710); its raw accessors are members of S"),
  (`Lean.ExtraModUses, `Lean.isExtraRevModUseExt, "an extension: code reads it through the extension API, whose \
    accessors record (EnvExtension.getState, Environment.lean:2341-2346; PersistentEnvExtension.getState, \
    :2814-2819; getModuleEntries, :2705-2710); its raw accessors are members of S"),
  (`Lean.Namespace, `Lean.namespacesExt, "an extension: code reads it through the extension API, whose accessors \
    record (EnvExtension.getState, Environment.lean:2341-2346; PersistentEnvExtension.getState, :2814-2819; \
    getModuleEntries, :2705-2710); its raw accessors are members of S"),
  (`Lean.Structure, `Lean.structureExt, "an extension: code reads it through the extension API, whose accessors \
    record (EnvExtension.getState, Environment.lean:2341-2346; PersistentEnvExtension.getState, :2814-2819; \
    getModuleEntries, :2705-2710); its raw accessors are members of S"),
  (`Lean.Util.CollectAxioms, `Lean.exportedAxiomsExt, "an extension: code reads it through the extension API, whose \
    accessors record (EnvExtension.getState, Environment.lean:2341-2346; PersistentEnvExtension.getState, \
    :2814-2819; getModuleEntries, :2705-2710); its raw accessors are members of S"),
  (`Lean.Util.ModuleUsage, `Lean.ModuleUsage.ext, "an extension: code reads it through the extension API, whose \
    accessors record (EnvExtension.getState, Environment.lean:2341-2346; PersistentEnvExtension.getState, \
    :2814-2819; getModuleEntries, :2705-2710); its raw accessors are members of S; a read of the usage writer's own \
    tables is marked unvouched (Environment.lean:1915-1918)"),
  (`Lean.Util.ModuleUsage, `Lean.ModuleUsage.ExtExport.ext, "the field of ExtExport, the usage writer's record of an \
    extension it reads with that extension's entries as writeModule exports them (collectExports, ModuleUsage.lean): \
    it holds the extension's handle, which holds no state of its own (the state lives in the environment, read through \
    the extension API, whose accessors record)"),
  (`Lean.Util.ModuleUsage.ContribWriter, `Lean.ModuleUsage.contribDigestExt, "an extension: code reads it through the \
    extension API, whose accessors record (EnvExtension.getState, PersistentEnvExtension.getState, getModuleEntries); \
    its raw accessors are members of S; it imports no state and has no module rows (moduleEntries false), so the trace \
    writer flags a read of its entries (ContribWriter.lean:33-43, Writer.lean:209-214)"),
  (`Lean.EnvExtension, `Lean.KeyedEntriesExtension.ext, "the field of KeyedEntriesExtension: the extension's handle, \
    which holds no state of its own (the state lives in the environment, read only through findEntries, which \
    records the entry question, EnvExtension.lean:419-429)"),
  (`Lean.Util.ModuleUsage.Writer, `Lean.ModuleUsage.ExtInfo.ext, "the field of ExtInfo, the trace writer's record of \
    an extension it reads (Writer.lean:107-108): it holds the extension's handle, which holds no state of its own (the \
    state lives in the environment, read through the extension API, whose accessors record)"),
  (`Lean.Util.ModuleUsage, `Lean.ModuleUsage.extE, "an extension: code reads it through the extension API, whose \
    accessors record (EnvExtension.getState, Environment.lean:2341-2346; PersistentEnvExtension.getState, \
    :2814-2819; getModuleEntries, :2705-2710); its raw accessors are members of S; a read of the usage writer's own \
    tables is marked unvouched (Environment.lean:1915-1918)"),
  (`Lean.Util.ModuleUsage, `Lean.ModuleUsage.extDigestsExtE, "an extension: code reads it through the extension API, whose \
    accessors record (EnvExtension.getState, Environment.lean:2341-2346; PersistentEnvExtension.getState, \
    :2814-2819; getModuleEntries, :2705-2710); its raw accessors are members of S; a read of the usage writer's own \
    tables is marked unvouched (Environment.lean:1915-1918)"),
  (`Lean.Util.ModuleUsage, `Lean.ModuleUsage.extDigestsExt, "an extension: code reads it through the extension API, \
    whose accessors record (EnvExtension.getState, Environment.lean:2341-2346; PersistentEnvExtension.getState, \
    :2814-2819; getModuleEntries, :2705-2710); its raw accessors are members of S; a read of the usage writer's own \
    tables is marked unvouched (Environment.lean:1915-1918)"),
  (`Lean.Util.ModuleUsage, `Lean.ModuleUsage.providesExt, "an extension: code reads it through the extension API, \
    whose accessors record (EnvExtension.getState, Environment.lean:2341-2346; PersistentEnvExtension.getState, \
    :2814-2819; getModuleEntries, :2705-2710); its raw accessors are members of S; a read of the usage writer's own \
    tables is marked unvouched (Environment.lean:1915-1918)"),
  (`Lean.Util.ModuleUsage, `Lean.ModuleUsage.tableExt, "an extension: code reads it through the extension API, whose \
    accessors record (EnvExtension.getState, Environment.lean:2341-2346; PersistentEnvExtension.getState, \
    :2814-2819; getModuleEntries, :2705-2710); its raw accessors are members of S; a read of the usage writer's own \
    tables is marked unvouched (Environment.lean:1915-1918)"),
  (`Lean.Environment, `Lean.EnvExtension.mk, "the constructor of an extension, which holds no state of its own (the \
    state lives in the environment)"),
  (`Lean.Environment, `Lean.EnvExtension.mk._flat_ctor, "the constructor of an extension, which holds no state of \
    its own (the state lives in the environment)"),
  (`Lean.Environment, `Lean.registerEnvExtension.unsafe_4, "registerEnvExtension's implementation: it builds an \
    extension at initialization"),
  (`Lean.Environment, `Lean.registerEnvExtension.unsafe_impl_5, "registerEnvExtension's implementation: it builds an \
    extension at initialization"),
  (`Lean.Environment, `Lean.EnvExtension.envExtensionsRef, "the extensions registered at initialization: no module's \
    data, Environment.lean:2031"),
  (`Lean.Environment, `Lean.EnvExtension.numTrackedExtsRef, "the number of generation-tracked extensions registered \
    at initialization, Environment.lean:2032"),
  (`Lean.Environment, `Lean.importReadMetadataRef, "each registered extension's read policy, set at registration: no \
    module's data, Environment.lean:1976-1982"),
  (`Lean.Environment, `Lean.initializingModuleRef, "the module whose initializers run, while they run (a name the \
    loader sets, `withInitializingModule`): no module's data, Environment.lean:2382-2384"),
  (`Lean.Environment, `Lean.extensionRegistrarsRef, "each extension's registrar, set at registration (a module's \
    name or the toolchain): no module's data, read only by `extensionRegistrar?`, Environment.lean:2386-2387"),
  (`Lean.ExtraModUses, `Lean.extraModUsesByChecksRef, "the extra module uses this process recorded \
    (ExtraModUses.lean:122-125): the compile's own records, which the usage writer writes"),
  (`Lean.ExtraModUses, `Lean.extraModUseCausesRef, "each extra module use this process recorded with its cause and \
    its declaration (ExtraModUses.lean, `noteExtraModUseCause`): the compile's own records, which the usage writer \
    reads"),
  (`Lean.Environment, `Lean.RealizationContext.realizeMapRef, "the realizations this process computed: empty when \
    made (Environment.lean:1341, 3911), filled only by realizeValue's callback (:4177-4186), whose reads of imports \
    are recorded as it runs")]

/-- The recorders of a read of an environment: a call to one records the read and returns its argument
(`noteUsageState`, `Lean/Util/UsedByChecks.lean`). -/
def stateRecorders : Array Name := #[`Lean.noteUsageState, `Lean.noteUsageStateNative]

/-- The private `implemented_by` targets of public declarations: a call of the public declaration compiles to a call of
its target, so a compile that calls only the public reader names the target in its code. -/
def publicImplTargets (env : Environment) : NameSet :=
  env.constants.fold (init := {}) fun acc n _ =>
    if isPrivateName n then acc else match Compiler.getImplementedBy? env n with
      | some t => if isPrivateName t then acc.insert t else acc
      | none => acc

/-- The recorder applications in `e`, each with the number of binders above it in `e`. -/
partial def recorderApps (e : Expr) (d : Nat := 0) (acc : Array (Expr × Nat) := #[]) : Array (Expr × Nat) :=
  match e with
  | .app .. =>
    let acc := match e.getAppFn with
      | .const c _ => if stateRecorders.contains c then acc.push (e, d) else acc
      | f => recorderApps f d acc
    e.getAppArgs.foldl (fun acc a => recorderApps a d acc) acc
  | .lam _ t b _ | .forallE _ t b _ => recorderApps b (d + 1) (recorderApps t d acc)
  | .letE _ t v b _ => recorderApps b (d + 1) (recorderApps v d (recorderApps t d acc))
  | .mdata _ b | .proj _ _ b => recorderApps b d acc
  | _ => acc

/-- The loose bound variable `k` of a recorder application at depth `d`, when its index and name arguments are the
index and name of that one variable (`noteUsageState ext.idx ext.name kind env`): the extension it records. -/
def recordedExt? (a : Expr) (d : Nat) : Option Nat := do
  let args := a.getAppArgs
  guard (args.size == 5)
  let proj (field : Name) (x : Expr) : Option Nat := do
    guard (x.getAppFn.isConstOf field && x.getAppNumArgs == 2)
    let .bvar k := x.appArg!.consumeMData | none
    guard (k ≥ d)
    return k - d
  let i ← proj ``Lean.EnvExtension.idx args[1]!
  let n ← proj ``Lean.EnvExtension.name args[2]!
  guard (i == n)
  return i

/--
Whether a value records the read it makes before it makes it (LINUX-2693): under its binders it is `let e := r; b`,
where every recorder call of `r` (`stateRecorders`) records the extension state of one binder `x` of type
`EnvExtension`, by `x`'s own index and name (`noteUsageState x.idx x.name kind env`, on a binder `env` of type
`Environment`), `r` names no member of `s`, and `b` reads through `x` and `e` alone: it names `x`, no other binder of
type `EnvExtension`, and no binder of type `Environment`, so every read in `b` is of the state the record names and
goes through `e`, the environment the recorder returned. A record of another extension (`noteUsageState 0 `forged`)
does not pass. The value may first refuse a copy of the descriptor (`if ext.refused then refuse else ...`, where the
refusal names no member of `s`); the shape above is then its other branch. This is the census's only way out of S, for
the private implementation of a public reader (`publicImplTargets`): `EnvExtension.getStateUnsafe` passes it; a later
edit that drops its record makes the census fail.
-/
partial def recordsBeforeRead (s : NameSet) (v : Expr) : Bool :=
  go v #[]
where
  -- each binder's kind: 1 an `Environment`, 2 an `EnvExtension`, 0 another
  go (e : Expr) (kinds : Array Nat) : Bool :=
    match e with
    | .lam _ ty b _ =>
      let ty := ty.consumeMData
      go b (kinds.push (if ty.isConstOf ``Lean.Environment then 1 else if ty.getAppFn.isConstOf ``Lean.EnvExtension then 2
        else 0))
    | .mdata _ b => go b kinds
    | .app .. =>
      let args := e.getAppArgs
      match e.getAppFn with
      | .const c _ =>
        (c == ``ite || c == ``dite) && args.size == 5 &&
          args[1]!.getUsedConstants.any ([`Lean.EnvExtension.refused, `Lean.PersistentEnvExtension.refused].contains ·) &&
          !(args[3]!.getUsedConstants.any s.contains) && go args[4]! kinds
      | _ => false
    | .letE _ _ r b _ =>
      let n := kinds.size
      -- binder `i` (outermost 0) is `bvar (n - 1 - i)` in `r` and `bvar (n - i)` in `b`
      let recs := recorderApps r
      let named := recs.filterMap fun (a, d) => (recordedExt? a d).bind fun k => if k < n then some (n - 1 - k) else none
      match named.toList.eraseDups with
      | [x] =>
        named.size == recs.size && x < n && kinds[x]! == 2 && !(r.getUsedConstants.any s.contains) &&
          (List.range n).any (fun i => kinds[i]! == 1 && r.hasLooseBVar (n - 1 - i)) &&
          !((List.range n).any fun i => kinds[i]! == 1 && b.hasLooseBVar (n - i)) &&
          b.hasLooseBVar (n - x) &&
          !((List.range n).any fun i => kinds[i]! == 2 && i != x && b.hasLooseBVar (n - i))
      | _ => false
    | _ => false

/-- The type that marks the toolchain's own registrations (`Lean.ToolchainMark`). -/
def markType : Name := `Lean.ToolchainMark

/-- Whether `ty`'s conclusion, under its binders and in any of its arguments (`IO (Option ToolchainMark)`), is a
toolchain mark. -/
def producesMark (ty : Expr) : Bool :=
  ty.getForallBody.getUsedConstants.contains markType

/--
The mark producers (LINUX-2693): every private declaration of a shipped module whose type's conclusion is a toolchain
mark, the private constructor of `ToolchainMark` and each helper module's mark constant (`toolchainMark`) included.
They join S: a compile that names one, through `import all` of its module or a built private name, could pass a mark it
did not mint (`registerPersistentEnvExtensionWithPolicy`'s `mark?`), so its record names a reader past the seal. Their
modules are not sealed: they are found by name, so check 1 does not ask for them.
-/
def markProducers (env : Environment) : NameSet :=
  env.constants.fold (init := {}) fun acc n ci =>
    if isPrivateName n && producesMark ci.type then acc.insert n else acc

/-- S, and the private implementations of public readers that left it because they record before they read
(`recordsBeforeRead`). -/
def unsealingWith (env : Environment) : NameSet × NameSet := Id.run do
  let consts := env.constants.fold (init := #[]) fun acc n ci =>
    if isPrivateName n && hasCode ci then acc.push (n, ci) else acc
  -- what each value reads, field copies left out (`readsOf`), once
  let reads : Std.HashMap Name (Array Name) := consts.foldl (init := {}) fun m (n, ci) =>
    m.insert n ((valueOf? ci).map (readsOf env) |>.getD #[])
  let mut s : NameSet := unrecordedSeeds.foldl (init := {}) fun s (m, u, _) =>
    let n := mkPrivateNameCore m u
    if env.contains n then s.insert n else s
  for (n, ci) in consts do
    if mentionsTypes env [`Lean.SealedData, `Lean.SealedDataImpl] ci.type ||
        (valueOf? ci).any (mentionsTypes env [`Lean.SealedData, `Lean.SealedDataImpl]) ||
        (isNative env n && mentionsSealedType env ci.type) ||
        (!sealedByForm env n && (valueOf? ci).any (takesApart env)) then
      s := s.insert n
  for n in markProducers env do
    s := s.insert n
  -- the extern names of a private native: the symbols its calls compile to
  let externs (n : Name) : Array String := match getExternAttrData? env n with
    | some d => d.entries.foldl (init := #[]) fun acc e => match e with
      | .standard _ f => acc.push f
      | _ => acc
    | none => #[]
  let impls := publicImplTargets env
  -- a candidate that is the implementation of a public reader and records before it reads stays out of S
  let leaves (s : NameSet) (n : Name) (ci : ConstantInfo) : Bool :=
    impls.contains n && (valueOf? ci).any (recordsBeforeRead s)
  let mut out : NameSet := {}
  let mut ss : NameSet := {}
  for n in s do
    match env.find? n with
    | some ci => if leaves s n ci then out := out.insert n else ss := ss.insert n
    | none => ss := ss.insert n
  s := ss
  let mut changed := true
  while changed do
    changed := false
    -- the export names of S's members: a private native bound to one is an alias of that member's code
    let exports : Std.HashSet String := s.foldl (init := {}) fun acc n =>
      match getExportNameFor? env n with
      | some e => acc.insert e.toString
      | none => acc
    for (n, ci) in consts do
      if s.contains n || out.contains n then continue
      if (reads.getD n #[]).any s.contains ||
          (Compiler.getImplementedBy? env n).any s.contains ||
          (isNative env n && (externs n).any exports.contains) then
        if leaves s n ci then out := out.insert n else s := s.insert n
        changed := true
    -- an implementation that left S while S was smaller must still pass the check against the larger S
    for n in out do
      if let some ci := env.find? n then
        unless leaves s n ci do
          out := out.erase n
          s := s.insert n
          changed := true
  return (s, out)

/-- S: the private declarations that unseal (see the module docstring). -/
def unsealing (env : Environment) : NameSet := (unsealingWith env).1

/-- Check 1: the members of `s` that lie outside the modules of `list`, with their modules; the mark producers
(`markProducers`), found by name, are exempt. -/
def check1 (env : Environment) (s : NameSet) (list : Array Name) : Array (Name × Name) := Id.run do
  let marks := markProducers env
  let mut acc := #[]
  for n in s do
    let m := modOf env n
    unless list.contains m || marks.contains n do acc := acc.push (n, m)
  return acc

def isAllowed (env : Environment) (n : Name) : Bool :=
  allowedNames.contains n || allowedIn.any (fun (a, am, _) => a == n && am == modOf env n)

/-- Whether `v` reads a member of `s` (`readsOf`; the quick test on every name first). -/
def readsAny (env : Environment) (s : NameSet) (v : Expr) : Bool :=
  (v.getUsedConstants.any s.contains && (readsOf env v).any s.contains) || takesApart env v

/-- Check 2: the public declarations whose code calls a member of `s`, or whose `implemented_by` target is one, and
that are not allowed. -/
def check2 (env : Environment) (s : NameSet) : Array (Name × Name) :=
  env.constants.fold (init := #[]) fun acc n ci =>
    if isPrivateName n || isAllowed env n || sealedByForm env n then acc
    else if (valueOf? ci).any (readsAny env s) ||
        (Compiler.getImplementedBy? env n).any s.contains then acc.push (n, modOf env n)
    else acc

/-- Check 3: the `import all` edges `(m, t)` into the list from a module outside it. -/
def check3 (edges : Array (String × String)) (list : Array Name) : Array String :=
  let names := list.map toString
  edges.filterMap fun (m, t) => if names.contains t && !names.contains m then some s!"{m} (import all {t})" else none

/-- Check 4: the public natives whose type mentions a sealed type and that are not allowed. -/
def check4 (env : Environment) : Array (Name × Name) :=
  env.constants.fold (init := #[]) fun acc n ci =>
    if isPrivateName n || isAllowed env n then acc
    else if isNative env n && mentionsSealedType env ci.type then acc.push (n, modOf env n)
    else acc

/-- The five public state accessors whose bodies name a private state primitive (Environment.lean); check 6 covers
them with the allowed readers. -/
def accessors : List Name := [`Lean.EnvExtension.modifyState, `Lean.EnvExtension.setState,
  `Lean.PersistentEnvExtension.addEntry, `Lean.PersistentEnvExtension.setState, `Lean.PersistentEnvExtension.modifyState]

/-- Check 6: the declarations of `names` whose code names a member of `s` and that a compile may copy into other code,
each with why: one that the inliner may inline (an inline attribute other than `noinline`, or none, which lets it
inline a small body), or one with a stored specialization entry. For a declaration with an `@[implemented_by]` target
the target is checked, and named after an arrow. Eliminators (auxiliary recursors), natives and declarations without
code are exempt. -/
def check6 (env : Environment) (s : NameSet) (names : List Name) : Array String := Id.run do
  let mut acc := #[]
  for n in names do
    let some ci := env.find? n | continue
    unless hasCode ci do continue
    if isAuxRecursor env n || (getExternAttrData? env n).isSome then continue
    let t := (Compiler.getImplementedBy? env n).getD n
    if (getExternAttrData? env t).isSome then continue
    let some tci := env.find? t | continue
    unless (valueOf? tci).any (readsAny env s) do continue
    let inl := Compiler.getInlineAttribute? env t != some .noinline
    let spec := (Compiler.LCNF.getSpecEntryCore? env t).isSome
    if inl || spec then
      let via := if t == n then "" else s!" -> {t}"
      acc := acc.push
        s!"{n} ({modOf env n}){via}:{if inl then " inlinable" else ""}{if spec then " specializable" else ""}"
  return acc

/-- The extension descriptor types (check 7). A binder's type counts when its head is one of them, seen through type
aliases (`SimplePersistentEnvExtension`, `TagDeclarationExtension`, `LCNF.DeclExt`, `optParam`). -/
def descriptorTypes : List Name := [`Lean.EnvExtension, `Lean.PersistentEnvExtension, `Lean.ScopedEnvExtension,
  `Lean.MapDeclarationExtension, `Lean.TagAttribute, `Lean.ParametricAttribute, `Lean.EnumAttributes,
  `Lean.KeyedDeclsAttribute]

/-- The refusal checks (check 7): `EnvExtension.refused` and its persistent and scoped kinds. -/
def refusalChecks : List Name := [`Lean.EnvExtension.refused, `Lean.PersistentEnvExtension.refused,
  `Lean.ScopedEnvExtension.refused]

/-- What a function that takes a descriptor may do only once it refused a copy of it (check 7): record a read, read or
write the state through a raw primitive, or run one of the descriptor's functions. -/
def guardedOps : List Name := [`Lean.noteUsageState, `Lean.noteUsageStateNative, `Lean.noteUsageStateIR,
  `Lean.noteUsageStateIRNative, `Lean.noteUsageDecl, `Lean.noteUsageDeclNative, `Lean.noteUsageDeclProviders,
  `Lean.noteUsageDeclProvidersNative, `Lean.noteUsageModule, `Lean.noteUsageModuleNative, `Lean.noteUsageModuleIR,
  `Lean.noteUsageModuleIRNative, `Lean.noteUsageScope,
  `Lean.noteUsageScopeNative, `Lean.PersistentEnvExtension.recordStateRead, `Lean.EnvExtension.getStateRaw,
  `Lean.EnvExtension.getStateRawUnsafe, `Lean.EnvExtension.modifyStateRaw, `Lean.EnvExtension.getStateImpl,
  `Lean.PersistentEnvExtension.getStateRaw, `Lean.PersistentEnvExtension.modifyStateRaw,
  `Lean.PersistentEnvExtension.getModuleEntriesRaw, `Lean.PersistentEnvExtension.getModuleIREntriesRaw,
  `Lean.PersistentEnvExtension.exportedEntriesRaw, `Lean.ScopedEnvExtension.getStateRaw,
  `Lean.ScopedEnvExtension.modifyScopes, `Lean.PersistentEnvExtension.addEntryFn,
  `Lean.PersistentEnvExtension.exportEntriesFn, `Lean.PersistentEnvExtension.addImportedFn,
  `Lean.ScopedEnvExtension.Descr.addEntry, `Lean.Compiler.LCNF.getDigestedDeclCore?,
  `Lean.Compiler.LCNF.getDigestedSigCore?]

/-- The functions that take a descriptor and do a guarded operation, but touch no state by it (check 7). -/
def refusalExempt : List (Name × String) := [
  (`Lean.stateStackModify, "runs the extension's `addEntry` on the states its caller passes, and reads no environment, \
    ScopedEnvExtension.lean:295-301; its auxiliary definitions (`_f`, `_sunfold`, `_unsafe_rec`) with it")]

/-- Whether the head of `t`, seen through type aliases (a definition of a type unfolded, at most `fuel` deep), is one of
`tys`. -/
partial def headIn (env : Environment) (tys : List Name) (t : Expr) (fuel : Nat := 16) : Bool :=
  let t := t.consumeMData
  match t.getAppFn with
  | .const c us =>
    tys.contains c || match fuel, env.find? c with
      | k + 1, some (.defnInfo d) =>
        d.type.getForallBody.isSort && headIn env tys ((d.value.instantiateLevelParams d.levelParams us).beta t.getAppArgs) k
      | _, _ => false
  | _ => false

/-- Whether a declaration of type `ty` takes an extension descriptor (`descriptorTypes`). -/
def takesDescriptor (env : Environment) (ty : Expr) : Bool :=
  go ty
where
  go : Expr → Bool
    | .forallE _ d b _ => headIn env descriptorTypes d || go b
    | .mdata _ b => go b
    | _ => false

/-- Whether `c` names a guarded operation (`guardedOps`), a private one by its name without the private prefix. -/
def isGuardedOp (c : Name) : Bool :=
  guardedOps.contains ((privateToUserName? c).getD c)

/-- Whether every guarded operation in `v` lies in a branch of an `if` (`ite`, `dite`) whose condition names a refusal
check (`refusalChecks`); with `guarded`, `v` is such a branch. -/
partial def refusesFirst (v : Expr) (guarded : Bool := false) : Bool :=
  match v with
  | .app .. =>
    let args := v.getAppArgs
    match v.getAppFn with
    | .const c _ =>
      if (c == ``ite || c == ``dite) && args.size == 5 &&
          args[1]!.getUsedConstants.any (refusalChecks.contains ·) then
        refusesFirst args[3]! true && refusesFirst args[4]! true
      else if !guarded && isGuardedOp c then false
      else args.all (refusesFirst · guarded)
    | f => refusesFirst f guarded && args.all (refusesFirst · guarded)
  | .lam _ t b _ | .forallE _ t b _ => refusesFirst t guarded && refusesFirst b guarded
  | .letE _ t x b _ => refusesFirst t guarded && refusesFirst x guarded && refusesFirst b guarded
  | .mdata _ b | .proj _ _ b => refusesFirst b guarded
  | .const c _ => guarded || !isGuardedOp c
  | _ => true

/-- Check 7 (LINUX-2693): the public declarations that take an extension descriptor and record a read, read or write
state through it, or run one of its functions (`guardedOps`) before they refuse a copy of it (`refusesFirst`): each
must refuse a descriptor that is not the registered object first, so that it neither records under a copy's name, which
hides a later read of the extension (`lean_usage_note_state`'s bit per index), nor runs a copy's functions. For a
declaration with an `@[implemented_by]` target the target is checked. The guarded operations themselves and
`refusalExempt` are exempt. -/
def check7 (env : Environment) : Array (Name × Name) :=
  env.constants.fold (init := #[]) fun acc n ci =>
    if isPrivateName n || isGuardedOp n || refusalExempt.any (·.1.isPrefixOf n) || !takesDescriptor env ci.type then acc
    else
      let t := (Compiler.getImplementedBy? env n).getD n
      match (env.find? t).bind valueOf? with
      | some v => if v.getUsedConstants.any isGuardedOp && !refusesFirst v then acc.push (n, modOf env n) else acc
      | none => acc

/-- The allowed declarations whose code names no member of `s`: an entry no longer needed. -/
def staleAllowed (env : Environment) (s : NameSet) : Array Name :=
  (allowed ++ writers).foldl (init := #[]) fun acc (n, _) =>
    match env.find? n with
    | some ci =>
      let t := (Compiler.getImplementedBy? env n).getD n
      let tv := (env.find? t).bind valueOf?
      if (valueOf? ci).any (readsAny env s) || tv.any (readsAny env s) ||
          (Compiler.getImplementedBy? env n).any s.contains || isAuxRecursor env n ||
          (isNative env n && mentionsSealedType env ci.type) then acc
      else acc.push n
    | none => acc

/-- The declarations check 6 covers in a scan: the allowed readers (those of `allowedIn` in their module) and the state
accessors. -/
def check6Names (env : Environment) : List Name :=
  (allowed ++ writers).map (·.1) ++ (allowedIn.filter fun (n, m, _) => env.contains n && modOf env n == m).map (·.1) ++
    accessors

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

/-- Check 5's inventory: the private extension and reference declarations of the modules `mods`, each as
`module name type-head`. -/
def stateInventory (env : Environment) (mods : Array Name) : Array String :=
  env.constants.fold (init := #[]) fun acc n ci =>
    if isPrivateName n && mods.contains (modOf env n) then
      match ci.type.getForallBody.getAppFn.constName? with
      | some h => if stateTypes.contains h then acc.push s!"{modOf env n} {(privateToUserName? n).getD n} {h}" else acc
      | none => acc
    else acc

/-- The structures whose values carry the imports' data (check 8). Each of their fields is classified in
`fieldClasses`; a field with no row fails the check, so a new field is classified when it is added. -/
def dataStructures : List Name := [`Lean.Kernel.Environment, `Lean.Environment, `Lean.EnvironmentHeader]

/-- How a field of a structure of `dataStructures` holds the imports' data (check 8). -/
inductive FieldClass where
  /-- The imports' data, with no seal of its own: a public reader of it must record its read. -/
  | imported
  /-- A value of a type whose public readers record what they read, or that is sealed (`ImportedConsts`, `ConstMap`,
  `SealedData`, a structure of `dataStructures`): reaching the value reads nothing. -/
  | closed
  /-- The compile's own data, or a setting, which no import's change alters. -/
  | own
deriving BEq

/-- Each field of the structures of `dataStructures`, with its class and why. -/
def fieldClasses : List (Name × Name × FieldClass × String) := [
  (`Lean.Kernel.Environment, `constants, .closed, "a ConstMap: its imported part is an ImportedConsts view, whose \
    public readers record (ConstTrie.lean)"),
  (`Lean.Kernel.Environment, `quotInit, .own, "set at import from whether the module's own header imports anything \
    (importModules: `!imports.isEmpty`), or by the module's own init_quot"),
  (`Lean.Kernel.Environment, `diagnostics, .own, "the kernel's counters of this compile"),
  (`Lean.Kernel.Environment, `allImportedConstsRaw, .closed, "an ImportedConsts view, whose public readers record"),
  (`Lean.Kernel.Environment, `importedExtraConsts, .closed, "an ImportedConsts view, whose public readers record"),
  (`Lean.Kernel.Environment, `extensions, .closed, "raw extension states: sealed (holdsRawStates), so every reader is \
    in S or allowed (checks 1 and 2)"),
  (`Lean.Kernel.Environment, `irBaseExts, .closed, "raw extension states: sealed (holdsRawStates)"),
  (`Lean.Kernel.Environment, `extGens, .own, "the generations of this branch's extensions"),
  (`Lean.Kernel.Environment, `trackedGen, .own, "a counter of this branch's writes"),
  (`Lean.Kernel.Environment, `header, .closed, "an EnvironmentHeader, whose fields are classified here"),
  (`Lean.Environment, `base, .closed, "kernel environments (classified here) holding raw extension states: sealed \
    (holdsRawStates)"),
  (`Lean.Environment, `serverBaseExts, .closed, "raw extension states: sealed (holdsRawStates)"),
  (`Lean.Environment, `checked, .closed, "a task of a kernel environment, whose fields are classified here"),
  (`Lean.Environment, `asyncConstsMap, .own, "the declarations this compile elaborates asynchronously"),
  (`Lean.Environment, `asyncCtx?, .own, "this compile's asynchronous branch"),
  (`Lean.Environment, `importRealizationCtx?, .own, "the values this compile realizes for imported declarations; \
    realizeConst replays what they add through replayConsts, which records (allowed above)"),
  (`Lean.Environment, `localRealizationCtxMap, .own, "the realization contexts of the module's own declarations"),
  (`Lean.Environment, `allRealizations, .own, "the constants this compile realized"),
  (`Lean.Environment, `isExporting, .own, "a setting of the compile"),
  (`Lean.Environment, `isRecordingDeps, .own, "a setting of the compile"),
  (`Lean.Environment, `synthCacheRaw?, .own, "this compile's instance results, whose reads were recorded when \
    computed"),
  (`Lean.Environment, `declChangeLog, .own, "this compile's log of its own writes"),
  (`Lean.Environment, `recordingConstGen, .own, "a counter of this compile"),
  (`Lean.Environment, `constAddedGens, .own, "a counter of this compile per constant it added"),
  (`Lean.Environment, `constGen, .own, "a counter of this compile"),
  (`Lean.EnvironmentHeader, `trustLevel, .own, "a setting of the compile"),
  (`Lean.EnvironmentHeader, `mainModule, .own, "the module's own name"),
  (`Lean.EnvironmentHeader, `isModule, .own, "whether the module's own file is a module file"),
  (`Lean.EnvironmentHeader, `imports, .own, "the module's own header: its direct imports"),
  (`Lean.EnvironmentHeader, `regions, .imported, "a compacted region per imported module"),
  (`Lean.EnvironmentHeader, `modulesRaw, .imported, "the closure's modules"),
  (`Lean.EnvironmentHeader, `moduleNamesRaw, .imported, "the closure's module names"),
  (`Lean.EnvironmentHeader, `moduleName2Idx, .imported, "the closure's positions by name"),
  (`Lean.EnvironmentHeader, `importAllModulesRaw, .imported, "the closure's modules loaded with import all"),
  (`Lean.EnvironmentHeader, `moduleDataSealed, .closed, "sealed (SealedData)")]

/-- The natives whose call records a read (Lean's usage recorders, `src/library/usage_digest.cpp`): an extern name
`lean_usage_note_…` or `lean_usage_record_…`. -/
def isRecorderHook (env : Environment) (n : Name) : Bool :=
  match getExternAttrData? env n with
  | some d => d.entries.any fun e => match e with
    | .standard _ f => f.startsWith "lean_usage_note" || f.startsWith "lean_usage_record"
    | _ => false
  | none => false

/-- The value whose code runs for `n`: its `implemented_by` target's, if it has one. -/
def codeOf? (env : Environment) (n : Name) : Option Expr := do
  let t := (Compiler.getImplementedBy? env n).getD n
  valueOf? (← env.find? t)

/-- The fields of `dataStructures` that check 8 finds unclassified (`struct field`), and the rows of `fieldClasses`
that name no field (`stale struct field`). -/
def fieldClassGaps (env : Environment) : Array String := Id.run do
  let mut out := #[]
  for st in dataStructures do
    unless isStructure env st do continue
    let fields := getStructureFields env st
    for f in fields do
      unless fieldClasses.any fun (s, g, _, _) => s == st && g == f do out := out.push s!"{st} {f}"
    for (s, g, _, _) in fieldClasses do
      if s == st && !fields.contains g then out := out.push s!"stale {st} {g}"
  return out

/-- The projection functions of the imported fields (`fieldClasses`), and those fields as `(structure, index)`, which a
raw projection (`Expr.proj`) names. -/
def importedFieldForms (env : Environment) : NameSet × Array (Name × Nat) := Id.run do
  let mut fns : NameSet := {}
  let mut raws := #[]
  for (st, f, c, _) in fieldClasses do
    unless c == .imported && isStructure env st do continue
    if let some p := getProjFnForField? env st f then fns := fns.insert p
    if let some i := (getStructureFields env st).findIdx? (· == f) then raws := raws.push (st, i)
  return (fns, raws)

/-- Whether `v` reads an imported field itself: it names one of its projection functions, projects one raw, or takes a
structure of `dataStructures` apart (an eliminator or a matcher); a field that `v` only copies into a new value of its
structure is moved, not read (`readsOf`). -/
def readsImportedField (env : Environment) (forms : NameSet × Array (Name × Nat)) (v : Expr) : Bool :=
  let v := dropFieldCopies env v
  let takesDataApart (c : Name) : Bool := match c with
    | .str s _ => dataStructures.contains s && (isAuxRecursor env c || isRecCore env c)
    | _ => false
  v.getUsedConstants.any (fun c => forms.1.contains c || takesDataApart c ||
      (Lean.Meta.isMatcherCore env c && ((env.find? c).bind valueOf?).any fun m => m.getUsedConstants.any takesDataApart)) ||
    (v.find? fun e => match e with
      | .proj t i _ => forms.2.contains (t, i)
      | _ => false).isSome

/-- Whether `n` is a helper check 8 follows into rather than reports: a private declaration, or an auxiliary one (a
name component that starts with `_`, a matcher). -/
def isHelper (env : Environment) (n : Name) : Bool :=
  isPrivateName n || n.isInternal || Lean.Meta.isMatcherCore env n

/-- The public declarations check 8 lets read an imported field without a record, each with why. -/
def check8Allowed : List (Name × String) := [
  (`Lean.Environment.freeRegions, "frees the imports' regions and returns IO Unit: no data reaches its caller, \
    Environment.lean"),
  (`Lean.Environment.setMainModule, "copies the header with another main module: every other field moves into the \
    new header unread, Environment.lean")]

/-- Whether `n`'s code applies a recorder (`isRecorderHook`), itself or through what it calls, within 12 calls. -/
def recordsRead (env : Environment) (n : Name) : Bool := Id.run do
  let mut stack : Array (Name × Nat) := #[(n, 0)]
  let mut seen : NameSet := {}
  while !stack.isEmpty do
    let (m, d) := stack.back!
    stack := stack.pop
    if seen.contains m then continue
    seen := seen.insert m
    if isRecorderHook env m then return true
    if d ≥ 12 then continue
    if let some v := codeOf? env m then
      for c in v.getUsedConstants do
        unless seen.contains c do stack := stack.push (c, d + 1)
  return false

/-- Check 8: the public declarations with code that read an imported field (`readsImportedField`), themselves or
through helpers (`isHelper`), and record no read: neither they nor anything they call applies a recorder
(`recordsRead`). A declaration sealed by its form (`sealedByForm`), allowed for check 2 (`isAllowed`, with its reason)
or allowed here (`check8Allowed`) passes. -/
def check8 (env : Environment) : Array (Name × Name) := Id.run do
  let forms := importedFieldForms env
  if forms.1.isEmpty && forms.2.isEmpty then return #[]
  -- the helpers that read an imported field, themselves or through other helpers
  let helpers := env.constants.fold (init := #[]) fun acc n ci =>
    if isHelper env n && hasCode ci then acc.push n else acc
  let mut reading : NameSet := helpers.foldl (init := {}) fun s n =>
    if (codeOf? env n).any (readsImportedField env forms) then s.insert n else s
  let mut changed := true
  while changed do
    changed := false
    for n in helpers do
      if reading.contains n then continue
      if (codeOf? env n).any fun v => v.getUsedConstants.any reading.contains then
        reading := reading.insert n
        changed := true
  let consts := env.constants.fold (init := #[]) fun acc n ci => acc.push (n, ci)
  let mut out := #[]
  for (n, ci) in consts do
    if isHelper env n || !hasCode ci || sealedByForm env n || isNoConfusion env n ||
        n matches .str _ "noConfusionType" || isAllowed env n || check8Allowed.any (·.1 == n) then
      continue
    unless (codeOf? env n).any fun v => readsImportedField env forms v || v.getUsedConstants.any reading.contains do
      continue
    unless recordsRead env n do out := out.push (n, modOf env n)
  return out

/-- Check 8's second half: the allowed readers (`allowed`, `writers`) whose reason says they record ("records …") and
whose code applies no recorder (`recordsRead`). -/
def check8Claims (env : Environment) : Array Name :=
  (allowed ++ writers).foldl (init := #[]) fun acc (n, why) =>
    if why.startsWith "records" && env.contains n && !recordsRead env n then acc.push n else acc

/-- The census lines of the environment `env`: one per finding of checks 1, 2 and 4 (and of check 1 without
`Lean.Util.ModuleUsage` in the list), one per loaded module and one per `import all` edge of a loaded module's header. -/
def report (env : Environment) : IO Unit := do
  let (s, out) := unsealingWith env
  -- the implementations of public readers: those that left S because they record before they read, and those in S
  let impls := publicImplTargets env
  for n in out do
    unless modOf env n == env.mainModule do
      IO.println s!"IMPLOUT {modOf env n} {(privateToUserName? n).getD n}"
  for n in markProducers env do
    unless modOf env n == env.mainModule do
      IO.println s!"MARK {modOf env n} {(privateToUserName? n).getD n}"
  for n in s do
    if impls.contains n && modOf env n != env.mainModule then
      IO.println s!"IMPLIN {modOf env n} {(privateToUserName? n).getD n}"
  for x in fmt (check1 env s sealedDataModules) do IO.println s!"C1 {x}"
  for x in fmt (check1 env s (sealedDataModules.filter (· != `Lean.Util.ModuleUsage))) do IO.println s!"C1W {x}"
  for x in fmt (check2 env s) do IO.println s!"C2 {x}"
  for x in fmt (check4 env) do IO.println s!"C4 {x}"
  for x in check6 env s (check6Names env) do IO.println s!"C6 {x}"
  for x in fmt (check7 env) do IO.println s!"C7 {x}"
  for x in fmt (check8 env) do IO.println s!"C8 {x}"
  for x in fieldClassGaps env do IO.println s!"FIELD {x}"
  for n in check8Claims env do IO.println s!"CLAIM {n}"
  for n in staleAllowed env s do IO.println s!"STALE {n}"
  for n in s do
    let m := modOf env n
    unless m == env.mainModule do
      IO.println s!"S {m} {(privateToUserName? n).getD n}"
      for sym in symbolsOf env n do IO.println s!"SYM {sym}"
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

/-- Scans each root of the toolchain, then each module no root reaches, in a `lean` process of its own, with the scan
sources in a temporary directory that no other compile of this file shares and that is removed even when a scan fails. -/
def scan (shared : String) : IO Scan := do
  let mods ← shippedModules
  if mods.isEmpty then throw <| IO.userError "census: no module found in the toolchain's lib/lean"
  let roots := (mods.filter (·.isAtomic)).qsort (toString · < toString ·)
  for r in expectedRoots do
    unless roots.contains r do throw <| IO.userError s!"census: the toolchain's lib/lean has no root {r}"
  let lean := (← IO.appPath).toString
  IO.FS.withTempDir fun dir => do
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
  let s := unsealing env
  let here := check1 env s sealedDataModules
  let isPlanted (u : Name) (n : Name) := n == u || privateToUserName? n == some u
  let planted1 := here.any fun (n, m) => m == env.mainModule && isPlanted `plantedRaw n
  let planted1n := here.any fun (n, m) => m == env.mainModule && isPlanted `plantedPrivateNative n
  let planted1a := here.any fun (n, m) => m == env.mainModule && isPlanted `plantedAlias n
  let planted1i := here.any fun (n, m) => m == env.mainModule && isPlanted `plantedRawNat n
  let planted1r := here.any fun (n, m) => m == env.mainModule && isPlanted `plantedRecordImpl n
  IO.println s!"check 1 (the list is complete): planted plantedRaw reported: {planted1}; planted native \
    plantedPrivateNative reported: {planted1n}; planted alias plantedAlias reported: {planted1a}; planted \
    implementation without a record plantedRawNat reported: {planted1i}; planted implementation that records first \
    plantedRecordImpl reported: {planted1r}; other modules: {(o.get "C1").toList}"
  let marksHere := markProducers env
  IO.println s!"mark producers (private, type ending in a toolchain mark): planted plantedMark found: \
    {marksHere.toList.any (isPlanted `plantedMark ·)}; shipped: {(dedup (o.get "MARK")).toList}"
  IO.println s!"implementations of public readers that leave S (record before they read): \
    {(dedup (o.get "IMPLOUT")).toList}; that stay: {(dedup (o.get "IMPLIN")).toList}"
  IO.println s!"check 1 without Lean.Util.ModuleUsage in the list: reports Lean.Util.ModuleUsage: \
    {(o.get "C1W").any (·.endsWith "(Lean.Util.ModuleUsage)")}"
  let v2 := check2 env s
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
  let c6 := check6 env s [`plantedInlineReader, `plantedSmallReader, `plantedSpecReader, `plantedGoodReader]
  let c6has (n w : String) := c6.any fun x => x.startsWith (n ++ " ") && (x.splitOn w).length > 1
  IO.println s!"check 6 (no compile copies an allowed reader): planted plantedInlineReader reported inlinable: \
    {c6has "plantedInlineReader" " inlinable"}; planted plantedSmallReader reported inlinable: \
    {c6has "plantedSmallReader" " inlinable"}; planted plantedSpecReader reported specializable: \
    {c6has "plantedSpecReader" " specializable"} and inlinable: {c6has "plantedSpecReader" " inlinable"}; control \
    plantedGoodReader reported: {c6.any (·.startsWith "plantedGoodReader ")}; others: {(o.get "C6").toList}"
  let c7 := check7 env
  IO.println s!"check 7 (each function that takes a descriptor refuses a copy first): planted plantedNoteFirst \
    reported: {c7.any (·.1 == `plantedNoteFirst)}; planted plantedNoRefusal reported: \
    {c7.any (·.1 == `plantedNoRefusal)}; control plantedRefusesFirst reported: {c7.any (·.1 == `plantedRefusesFirst)}; \
    others: {(dedup (o.get "C7")).toList}"
  let c8 := check8 env
  IO.println s!"check 8 (every public reader of an imported field records): planted plantedHeaderNames reported: \
    {c8.any (·.1 == `plantedHeaderNames)}; planted plantedHeaderViaHelper reported: \
    {c8.any (·.1 == `plantedHeaderViaHelper)}; control plantedHeaderNamesRecorded reported: \
    {c8.any (·.1 == `plantedHeaderNamesRecorded)}; fields of dataStructures not classified: \
    {(dedup (o.get "FIELD")).toList}; others: {(dedup (o.get "C8")).toList}"
  IO.println s!"check 8 (an allowed reader that says it records records): planted plantedClaimsRecord reported: \
    {(check8Claims env).contains `plantedClaimsRecord}; others: {(dedup (o.get "CLAIM")).toList}"
  IO.println s!"allowed entries whose code names no member of S: {(o.get "STALE").toList}"
  IO.println s!"constructor of PlantedBox in S: \
    {s.toList.any fun n => (privateToUserName? n).getD n == `PlantedBox.mk}"
  let inS (u : Name) := s.toList.any fun n => privateToUserName? n == some u
  IO.println s!"state-array field copied by an update, plantedCopy, in S: {inS `plantedCopy}; projected and \
    inspected, plantedInspect, in S: {inS `plantedInspect}"
  IO.println s!"state array taken apart by the eliminator, plantedCases, in S: {inS `plantedCases}; by a pattern, \
    plantedMatch, in S: {inS `plantedMatch}; by a raw projection, plantedProj, in S: {inS `plantedProj}"
  IO.println s!"SealRedTeam's shapes: direct-read={inS `projectedNormally} copy-control={inS `copiedNormally} \
    expr-proj-read={inS `projectedByExpr} alias-read={inS `aliasReader}"
  let c4 := check4 env
  IO.println s!"SealRedTeam's second shapes: public-direct={v2.any (·.1 == `projectedPublicDirect)} \
    public-expr={v2.any (·.1 == `projectedPublicByExpr)} public-alias={v2.any (·.1 == `projectedPublicAlias)} \
    direct-native={c4.any (·.1 == `publicDirectNative)} alias-native={c4.any (·.1 == `publicAliasedNative)} \
    no-recorder-in-S={inS `noRecordImpl} no-recorder-public-reported={v2.any (·.1 == `noRecordPublic)} \
    wrong-recorder-in-S={inS `lyingRecordImpl} wrong-recorder-public-reported={v2.any (·.1 == `lyingRecordPublic)}"
  let rawStructs := env.constants.fold (init := #[]) fun acc n ci =>
    if (ci matches .inductInfo _) && Lean.ModuleUsage.holdsRawStates env n then
      acc.push (toString ((privateToUserName? n).getD n))
    else acc
  IO.println s!"structures holding raw extension states (their extraction forms are sealed): \
    {(rawStructs.qsort (· < ·)).toList}"
  -- every eliminator, no-confusion principle and matcher of those structures is sealed by its form
  let unsealed := env.constants.fold (init := #[]) fun acc n ci =>
    let elim := match n with
      | .str s _ => Lean.ModuleUsage.holdsRawStates env s &&
        (isAuxRecursor env n || isRecCore env n || isNoConfusion env n)
      | _ => false
    let matcher := Lean.Meta.isMatcherCore env n && (valueOf? ci).any fun v =>
      v.getUsedConstants.any fun c => match c with
        | .str s _ => Lean.ModuleUsage.holdsRawStates env s && isAuxRecursor env c
        | _ => false
    if (elim || matcher) && !Lean.ModuleUsage.takesApartConst env n then acc.push (toString n) else acc
  IO.println s!"eliminators, no-confusion principles and matchers of those structures not sealed by their form: \
    {(unsealed.qsort (· < ·)).toList}"
  -- S equals the shipped readers, and its symbols the shipped symbols
  let computed := dedup (o.get "S")
  let shipped := dedup (sealedDataReaders.map fun (m, u) => s!"{m} {u}")
  IO.println s!"readers (Lean.sealedDataReaders equals S): missing from the list: \
    {(computed.filter (!shipped.contains ·)).toList}; listed but not in S: {(shipped.filter (!computed.contains ·)).toList}"
  let syms := dedup (o.get "SYM")
  let shippedSyms := dedup sealedDataSymbols
  IO.println s!"symbols (Lean.sealedDataSymbols equals the symbols of S): missing from the list: \
    {(syms.filter (!shippedSyms.contains ·)).toList}; listed but not of S: {(shippedSyms.filter (!syms.contains ·)).toList}"
  let seeds := dedup (o.get "SEED")
  IO.println s!"unrecorded seeds found: \
    {(unrecordedSeeds.filter fun (m, u, _) => !seeds.contains s!"{m} {u}").map (fun (m, u, _) => s!"{m} {u}") |>.isEmpty}"
  -- every private field of the header (the closure's modules, their names and positions, its `import all` subset and
  -- the sealed module data) is shipped as a reader: code that names one, by `open private` or `evalConst`, reads the
  -- closure with no record
  let hdrFields := (getStructureFieldsFlattened env ``Lean.EnvironmentHeader (includeSubobjectFields := false))
    |>.filterMap fun f => (getProjFnForField? env ``Lean.EnvironmentHeader f).filter isPrivateName
  IO.println s!"private fields of EnvironmentHeader: {hdrFields.size}; missing from Lean.sealedDataReaders: \
    {(hdrFields.filter fun p => !shipped.contains s!"Lean.Environment {(privateToUserName? p).getD p}").toList}"
  let fmt (ns : Array Name) : List String :=
    (ns.map fun n => toString ((privateToUserName? n).getD n)).qsort (· < ·) |>.toList
  -- every public declaration whose result type names `ModuleIdx`, or a type that holds it (a type alias whose value
  -- names it, a structure or inductive whose constructor takes it, transitively; matched as constants, before any
  -- unfolding: it is `Nat`), is reviewed (`natPositionReturns`): each records the question that decides the number
  let typeFormers := env.constants.fold (init := #[]) fun acc n ci => match ci with
    | .defnInfo dv => if (resultType dv.type).isSort then acc.push (n, ci) else acc
    | .inductInfo _ => acc.push (n, ci)
    | _ => acc
  let posTypes : Std.HashSet Name := Id.run do
    let mut s : Std.HashSet Name := ({} : Std.HashSet Name).insert ``Lean.ModuleIdx
    let mut changed := true
    while changed do
      changed := false
      for (n, ci) in typeFormers do
        if s.contains n then continue
        let holds : Bool := match ci with
          | .defnInfo dv => dv.value.getUsedConstants.any (s.contains ·)
          | .inductInfo iv => iv.ctors.any fun c =>
            (env.find? c).any fun cc => cc.type.getUsedConstants.any (s.contains ·)
          | _ => false
        if holds then
          s := s.insert n
          changed := true
    return s
  let natReturns := env.constants.fold (init := #[]) fun acc n ci => Id.run do
    if isPrivateName n || n.isInternal || ci.isTheorem || isAuxRecursor env n || Lean.Meta.isMatcherCore env n then
      return acc
    let r := resultType ci.type
    if !r.getUsedConstants.any posTypes.contains then return acc
    if r.getAppFn.constName?.any natPositionClasses.contains then return acc
    return acc.push n
  let reviewed := natPositionReturns.map (·.1)
  IO.println s!"declarations returning a position as a number, not reviewed: \
    {fmt (natReturns.filter (!reviewed.contains ·))}; reviewed but returning none: \
    {fmt (reviewed.filter (!natReturns.contains ·)).toArray}"
  IO.println s!"planted transitive helper plantedRawNat in S: \
    {s.toList.any (fun n => privateToUserName? n == some `plantedRawNat)}"
  -- check 5: private state of the sealed modules is a reader or explained
  let explained := stateExplained.map fun (m, u, _) => s!"{m} {u}"
  let unexplained := (o.get "STATE").filter fun x =>
    let key := " ".intercalate ((x.splitOn " ").take 2)
    !computed.contains key && !explained.contains key
  IO.println s!"check 5 (private state of the sealed modules is a reader or explained): planted plantedRef reported: \
    {(stateInventory env #[env.mainModule]).any (·.splitOn " " |>.any (·.endsWith "plantedRef"))}; \
    unexplained: {unexplained.toList}"
