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
  specKeys := #[], sealedReads := #[], sealedReadsComplete := true }

/-- `Fix.R`'s last compile: it used `used`, and `Fix.A` provided what it provides now. -/
def usageOf (used : Array (Name × Array (Name × ModuleUsage.Digest))) : UsageSidecar := {
  noskip := false, moduleDigest := d 10, closure := d 11, digested := #[(`Fix.A, d 3)], importedClosures := {},
  importedDigests := {}, own := {}, used, extra := #[], resolvedDigest := d 12, resolvedAll := false,
  sealedReads := #[], sealedReadsComplete := true, providesDigest := d 13, provides := (#[], #[]), indirect := #[],
  specKeys := #[], specLookups := #[], found := #[], foundAll := none, readDecls := #[], readModules := #[],
  readScopes := #[], readStates := #[], readInstances := #[], readHeaders := #[] }

/-- The facts of `Fix.R`, whose closure is `Fix.A` alone and unchanged, with `kindP` for what `Fix.P` is. -/
def factsOf (used : Array (Name × Array (Name × ModuleUsage.Digest))) (kindP : ModuleKind) : Facts Id :=
  let f : Facts Id := {
    module := `Fix.R, eligible := .ok ()
    closure := #[{name := `Fix.A, isModuleFile := false, workspace := true}]
    directImports := #[{module := `Fix.A, importAll := some false, workspace := true}]
    binding := .ok (), modsys := .ok (), closureChangedFast := false, recordedClosure := default
    usage := .ok (usageOf used)
    view := fun m => if m == `Fix.A then some impA else none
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

-- the closure check refuses before any row: Lake's own build answers this way for a provider that left
#guard decidePure { factsOf usedP .otherWorkspace with recordedClosure := d 99 } ==
  .compile {rule := "closure-changed"}
    "its import closure changed, or a direct import has no usage record that shows its closure, so a name it looked up, \
      used or referred to may resolve elsewhere"

-- The toolchain index across decisions (round 3's review): a walk skips the modules of the current decision's closure,
-- so the walk of decision A, whose closure held `Fix.W`, read the toolchain root `Fix.T` but not `Fix.W`, which `Fix.T`
-- imports. Decision B's closure does not hold `Fix.W`, so its walk reads it, and `Fix.W` declares `Fix.w`, which `Fix.C`
-- now declares too. The index built from A's walk must not let B skip its walk: B decides with the index as without it.
def impC : UsageImport := {impA with provides := (#[`Fix.w], #[]), providesDigest := d 30}
def factsB (ix? : Option ToolchainIndex) : Facts Id := {
  module := `Fix.R, eligible := .ok ()
  closure := #[{name := `Fix.C, isModuleFile := false, workspace := true}]
  directImports := #[{module := `Fix.T, importAll := some false, workspace := false},
    {module := `Fix.C, importAll := some false, workspace := true}]
  binding := .ok (), modsys := .ok (), closureChangedFast := false, recordedClosure := default
  usage := .ok (usageOf #[])
  view := fun m => if m == `Fix.C then some impC else none
  kind := fun _ => .toolchain, extraRecorded := fun _ => none, extraOlean := fun _ => true, prefetch := fun _ => pure ()
  importOrder := #[`Fix.T, `Fix.C], resolved := none, modsysKernel := fun ms => ms.map fun _ => some #[]
  toolchainKernel := some #[(`Fix.T, #[(`Fix.t).hash]), (`Fix.W, #[(`Fix.w).hash])]
  toolchainIndex? := ix? }
/-- The index after decision A's walk, which skipped `Fix.W`, a module of A's closure. -/
def ixA : ToolchainIndex := ToolchainIndex.add {} #[(`Fix.T, #[(`Fix.t).hash])]
#guard Id.run (kernelDuplicate? (factsB none) (usageOf #[]) #[(`Fix.C, impC)]) ==
  some ({rule := "kernel-duplicate", module? := `Fix.C},
    "Fix.C, whose provides changed, declares a kernel constant that Fix.W declares")
#guard Id.run (kernelDuplicate? (factsB (some ixA)) (usageOf #[]) #[(`Fix.C, impC)]) ==
  Id.run (kernelDuplicate? (factsB none) (usageOf #[]) #[(`Fix.C, impC)])

-- decision records: Lake's reader takes a record of the current format version, and refuses one of another version and
-- one without a version
def rec (fields : List (String × Json)) : Json :=
  Json.mkObj (fields ++ [("module", ModuleUsage.nameToJson `T.B), ("kind", toJson "terminal")])
#guard (DecisionRecord.ofJson? (DecisionRecord.render `T.B "terminal" [("result", toJson "kept")])) matches .ok _
#guard DecisionRecord.formatVersion == 1
#guard (DecisionRecord.ofJson? (rec [("version", toJson (2 : Nat))])) matches .error _
#guard (DecisionRecord.ofJson? (rec [])) matches .error _
#guard (DecisionRecord.ofJson? (rec [("version", toJson (1 : Nat))])) matches .ok _

