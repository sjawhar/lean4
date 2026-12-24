/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Meta.Tactic.Grind.Extension
import Lean.Util.UsedByChecks
import all Lean.ScopedEnvExtension  -- for the raw state reader of `Extension.getStateByKey`
public section

/-!
Grind's extension states read by key (LINUX-4034, Key 2 of LINUX-2693's finer keys), for grind's own run only. In a
module of its own: the raw
state reader it needs takes `import all Lean.ScopedEnvExtension`, which in `Grind.Extension` would change how the
compiler sees the stock getters there, and so the heartbeats of code that names them.
-/

namespace Lean.Meta.Grind

/--
The state of `ext` in effect, read by key (`noteTreeKeyed`) rather than as a read of the whole state: grind's symbol
look-ups (`Theorems.retrieve?`, `updateIndicesFound`) and the names it asks about (`Theorems.contains`, `find`,
`isErased`, cases types, `funCC`, extensionality theorems) record what a compile saw of it. Only grind's own run reads
it so (`Grind.mkParamsByKey`, `Grind.getLiaExtensionsByKey`); code that lists the theorems (`Theorems.getOrigins`)
uses a whole-read getter.
-/
@[noinline] private def Extension.getStateByKey (ext : Extension) (env : Environment) : ExtensionState :=
  -- usage precision: exact
  -- usage selector: loaded
  noteTreeKeyed ext.ext.name (ext.getStateRaw env)

/-! Grind's adapter for the usage writer's `index` questions (`ModuleUsage.IndexFamily`, S5a): it reads a state raw, as
the getter above does, from the extension state the writer hands it. -/

open ModuleUsage

private unsafe def grindTopStateUnsafe (raw : EnvExtensionState) : Option ExtensionState :=
  match (unsafeCast raw : ScopedEnvExtension.StateStack Unit Unit ExtensionState).stateStack with
  | top :: _ => some top.state
  | [] => none

private unsafe def grindFamilyUnsafe : IndexFamily where
  id := 4
  rows e :=
    match (unsafeCast e : ScopedEnvExtension.Entry Entry) with
    | .global ge => (Entry.indexRows ge).map fun (kind, names, words) =>
      let target : EnvExtensionEntry := match ge with
        | .ematch thm => unsafeCast (storedTheorem thm)
        | .inj thm => unsafeCast (storedTheorem thm)
        | _ => unsafeCast ge
      { kind, names, words, target }
    | .scoped .. => #[]
  nameFacts? := some fun raw n dig => ((grindTopStateUnsafe raw).map (·.indexNameFacts n dig)).getD .absent
  symbolFacts? := some fun raw t sym dig =>
    ((grindTopStateUnsafe raw).map (·.indexSymbolFacts t sym dig)).getD (.absent, #[])
  holds? := some fun raw n => ((grindTopStateUnsafe raw).map (·.indexHolds n)).getD false

@[implemented_by grindFamilyUnsafe] private opaque grindFamily : IndexFamily

builtin_initialize registerIndexFamily grindFamily

end Lean.Meta.Grind
