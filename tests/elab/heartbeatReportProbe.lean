import Lean
open Lean Meta Elab Command Term

/-!
The heartbeat probe of LINUX-4034's `c-heartbeats` check on the release line (LINUX-2693): one command per kind of read
that usage recording records (`hbprobe.kind.<simp|grind|inst|body>`), one per recording site the release has
(`hbprobe.site.<site>.<lookup>`, one for each of `Lean.Util.UsedByChecks`'s recording hooks that a public lookup
reaches), and for each its twin `hbprobe.control.<the probe's full name>` (for example
`hbprobe.control.hbprobe.kind.simp`, the names the harness's `probe_of` reads), which runs the same read and counts
exactly one heartbeat more, first, when usage recording is on (`bump`). `hbprobe.control.base` is LINUX-2693's +1 control
alone. Each command calls a recorded lookup alone, not a whole tactic. The commands are written with their full names,
outside every namespace: `.hbreport`'s name column is the declId as written.

Before each pair, `hbprobe_warm` makes the same read once (its row is named for its syntax kind, an ordinary command),
so that what a read's first use forces in the environment counts in neither the probe's row nor its twin's.

Compiled with `LEAN_HEARTBEAT_REPORT=1` and `-DElab.async=false`, once with recording on and once off, every command's
`.hbreport` row must be the same, and each twin's `used` must be its probe's plus 1 with recording on
(`heartbeatReportProbeCheck.lean` compiles this file both ways and checks both, and that every site has its probe).

Each probe and twin ends, after its read, with a heartbeat check against a budget of 1 (`finalCheck`), so that check is
the command's largest used/budget, the one its `.hbreport` row keeps, and it counts everything the command allocated
since its counted scope began, the twin's +1 included. The check throws, which the command catches, in every compile
alike.
-/

namespace HbProbe

/-- Whether `a` is at address 0, which it never is: a use of `a` that the compiler cannot drop. -/
@[noinline] unsafe def atZeroImpl {α : Type} (a : α) : Bool := ptrAddrUnsafe a == 0

@[implemented_by atZeroImpl] opaque atZero {α : Type} (a : α) : Bool

/-- Keeps the value `a` a probe computed. -/
def keep {α : Type} (a : α) : MetaM Unit := do
  if atZero a then throwError "hbprobe: a value at address 0"

/-- Before its read, every command makes these calls; a twin (`twin`) with usage recording on adds one heartbeat, as
LINUX-4034's control `tests/elab/heartbeatReportControl.lean` does. Probe and twin make the same calls and differ only
in the value set, so nothing else they count differs. -/
@[noinline] def bump (twin : Bool) : MetaM Unit := do
  let on ← (usageRecordingEnabled : BaseIO Bool)
  let n ← IO.getNumHeartbeats
  IO.setNumHeartbeats (n + if twin && on then 1 else 0)

/-- The command's tightest heartbeat check: the budget is 1, so the check throws a heartbeat exception, a runtime one,
which the command catches (`tryCatchRuntimeEx`). -/
def finalCheck : CoreM Unit :=
  tryCatchRuntimeEx (Core.checkMaxHeartbeatsCore "hbprobe" `hbprobe 1) fun _ => pure ()

/-- A reducible alias of a class whose unfolding the instance index stops before (a `let`): `getInstances` also reads
the instance table of the alias, which the index keys its lookup under. -/
abbrev HbAlias (α : Type) : Type := let β := α; ToString β

/-- The read that the probe `action` makes: a recorded lookup alone, in this command's `TermElabM` context. -/
def runAction (action : Name) : TermElabM Unit := do
  match action with
  | `base => pure ()
  -- the simp set, as simp's rewriting queries it: the post tree, for `1 + 0`
  | `kind.simp =>
    let s ← getSimpTheorems
    keep (← s.post.getMatchWithExtra (mkNatAdd (mkNatLit 1) (mkNatLit 0)))
  -- grind's theorem set, as its E-matching looks up the theorems of a symbol it found
  | `kind.grind =>
    let s ← Grind.grindExt.getEMatchTheorems
    keep (s.retrieve? ``Nat.succ)
  -- the instance table, as instance synthesis reads it; with no budget of its own, so that `finalCheck` is the
  -- command's largest used/budget (a check with budget 0 is skipped)
  | `kind.inst =>
    withOptions (synthInstance.maxHeartbeats.set · 0) do
      keep (← synthInstance (mkApp (mkConst ``ToString [levelZero]) (mkConst ``Nat)))
  -- a core definition's body, as the kernel unfolds it to check a declaration
  | `kind.body => withoutModifyingEnv do
    let len ← mkAppM ``List.length #[← mkListLit (mkConst ``Nat) [mkNatLit 1, mkNatLit 2]]
    let type ← mkEq len (mkNatLit 2)
    addDecl (.thmDecl { name := `_hbprobe_body, levelParams := [], type, value := ← mkEqRefl (mkNatLit 2) })
  -- `noteResolved`: the module of one imported name
  | `site.resolve.moduleOf => keep ((← getEnv).getModuleHandleFor? ``Nat.add)
  -- `noteAllResolved`: the module of every imported name
  | `site.resolve.all => keep (← getEnv).const2ModHandle
  -- `noteFound`: an imported declaration's data read by name, here a class's out-parameter positions
  | `site.found.outParams => keep (getOutParamPositions? (← getEnv) ``HAdd)
  -- `noteUsageHeaders` and `noteFoundAll`: the imported modules' header data, all at once
  | `site.header.moduleData => keep (← getEnv).header.moduleData
  -- `noteUsageDecl`: a declaration's entry in a parametric attribute
  | `site.decl.paramAttr => keep (Linter.deprecatedAttr.getParam? (← getEnv) ``Nat.add)
  -- `noteUsageState`: a persistent extension's imported state, read through its public `getState`
  | `site.state.simp => keep (Meta.simpExtension.getState (← getEnv))
  -- `noteUsageScope`: one namespace's entries of the namespace table
  | `site.scope.isNamespace => keep ((← getEnv).isNamespace `Nat)
  -- `noteUsageInstance`: instance synthesis's lookup of a class's instances
  | `site.instance.getInstances =>
    keep (← SynthInstance.getInstances (mkApp (mkConst ``ToString [levelZero]) (mkConst ``Nat)))
  -- `noteUsageInstance` of the alias the instance index keys a lookup under, beside the class
  | `site.instance.getInstancesAlias =>
    keep (← SynthInstance.getInstances (mkApp (mkConst ``HbAlias) (mkConst ``Nat)))
  | _ => throwError "hbprobe: no probe {action}"

syntax (name := hbprobeCmd) "hbprobe " declId " runs " ident : command

/-- A probe command `hbprobe NAME runs ACTION`: a twin when `NAME` is under `hbprobe.control`; probe and twin alike call
`bump` before the read. The counted scope starts right before `bump` (`withCurrHeartbeats`), so that what the command
does before it, which can depend on the command's syntax and so on its name, counts in no row. -/
@[command_elab hbprobeCmd] def elabProbe : CommandElab := fun stx => do
  let twin := (`hbprobe.control).isPrefixOf stx[1][0].getId
  let action := stx[3].getId
  liftTermElabM <| withCurrHeartbeats do
    bump twin
    runAction action
    finalCheck

syntax (name := hbprobeWarmCmd) "hbprobe_warm " ident : command

/-- `hbprobe_warm ACTION`: makes the read of `ACTION` once, before its probe and twin, so that a first use forces what
it forces here. -/
@[command_elab hbprobeWarmCmd] def elabWarm : CommandElab := fun stx =>
  liftTermElabM (runAction stx[1].getId)

end HbProbe

hbprobe hbprobe.control.base runs base
hbprobe_warm kind.simp
hbprobe hbprobe.kind.simp runs kind.simp
hbprobe hbprobe.control.hbprobe.kind.simp runs kind.simp
hbprobe_warm kind.grind
hbprobe hbprobe.kind.grind runs kind.grind
hbprobe hbprobe.control.hbprobe.kind.grind runs kind.grind
hbprobe_warm kind.inst
hbprobe hbprobe.kind.inst runs kind.inst
hbprobe hbprobe.control.hbprobe.kind.inst runs kind.inst
hbprobe_warm kind.body
hbprobe hbprobe.kind.body runs kind.body
hbprobe hbprobe.control.hbprobe.kind.body runs kind.body
hbprobe_warm site.resolve.moduleOf
hbprobe hbprobe.site.resolve.moduleOf runs site.resolve.moduleOf
hbprobe hbprobe.control.hbprobe.site.resolve.moduleOf runs site.resolve.moduleOf
hbprobe_warm site.resolve.all
hbprobe hbprobe.site.resolve.all runs site.resolve.all
hbprobe hbprobe.control.hbprobe.site.resolve.all runs site.resolve.all
hbprobe_warm site.found.outParams
hbprobe hbprobe.site.found.outParams runs site.found.outParams
hbprobe hbprobe.control.hbprobe.site.found.outParams runs site.found.outParams
hbprobe_warm site.header.moduleData
hbprobe hbprobe.site.header.moduleData runs site.header.moduleData
hbprobe hbprobe.control.hbprobe.site.header.moduleData runs site.header.moduleData
hbprobe_warm site.decl.paramAttr
hbprobe hbprobe.site.decl.paramAttr runs site.decl.paramAttr
hbprobe hbprobe.control.hbprobe.site.decl.paramAttr runs site.decl.paramAttr
hbprobe_warm site.state.simp
hbprobe hbprobe.site.state.simp runs site.state.simp
hbprobe hbprobe.control.hbprobe.site.state.simp runs site.state.simp
hbprobe_warm site.scope.isNamespace
hbprobe hbprobe.site.scope.isNamespace runs site.scope.isNamespace
hbprobe hbprobe.control.hbprobe.site.scope.isNamespace runs site.scope.isNamespace
hbprobe_warm site.instance.getInstances
hbprobe hbprobe.site.instance.getInstances runs site.instance.getInstances
hbprobe hbprobe.control.hbprobe.site.instance.getInstances runs site.instance.getInstances
hbprobe_warm site.instance.getInstancesAlias
hbprobe hbprobe.site.instance.getInstancesAlias runs site.instance.getInstancesAlias
hbprobe hbprobe.control.hbprobe.site.instance.getInstancesAlias runs site.instance.getInstancesAlias
