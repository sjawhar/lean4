import SplitMod.PrivUse
import Lean

/-! A non-module file, as machcsl-riscv's generated axiom probes are (`tools/perf/axiom_probe.sh`,
`tools/ipgate/IPAudit.lean`): every module is loaded at the private level, and `collectAxioms`
trusts each imported module's stored entry. -/

open Lean in
run_cmd do
  -- Control: `usesPriv`'s own entry comes from the private run of `SplitMod.PrivSorry`.
  let direct ← collectAxioms ``usesPriv
  unless direct.contains ``sorryAx do
    throwError "control failed: usesPriv reports {direct}, expected sorryAx"
  -- Probe: `usesUsesPriv`'s entry was stored by `SplitMod.PrivUse`, a plain importer.
  let downstream ← collectAxioms ``usesUsesPriv
  unless downstream.contains ``sorryAx do
    throwError "usesUsesPriv reports {downstream}: the sorry of privSorry is hidden"
