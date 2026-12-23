import Lean
/-!
The release's default usage keys (LINUX-4034's hand-off condition): a release runs by default exactly the finer keys
whose code it holds, simp, grind and inst (Key 2) and the closure join (`closure-join`), and reads every other key whole
(`UsageKey.releaseDefaultOff`), so that a key named only in `UsageKey` decides nothing until its code lands.
-/
open Lean.ModuleUsage

/-- The keys a release runs by default: those `UsageKey.releaseDefaultOff` does not name, in `UsageKey.all`'s order. -/
def defaultOn : Array String :=
  (UsageKey.all.filter fun k => !UsageKey.releaseDefaultOff.any (·.name == k.name)).map (·.name)

/-- info: on by default: #[simp, grind, inst, closure-join]; read whole by default:
#[modnames, importers, nsconsts, extradecl, bodies, tables] -/
#guard_msgs in
#eval IO.println s!"on by default: {defaultOn}; read whole by default:\n{UsageKey.releaseDefaultOff.map (·.name)}"
