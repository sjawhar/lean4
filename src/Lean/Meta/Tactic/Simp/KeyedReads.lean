/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Meta.Tactic.Simp.Attr
import Lean.Util.UsedByChecks
import all Lean.ScopedEnvExtension  -- for the raw state reader of the getters below, which read by key
public section

/-!
The simp set and the simprocs read by key (LINUX-2693 Key 2), for the simp tactics' own context only
(`Lean.Elab.Tactic.mkSimpContextByKey`). They sit in a module of their own: the raw state reader they need takes
`import all Lean.ScopedEnvExtension`, which in `SimpTheorems` or `Simproc` would change how the compiler sees the stock
getters there (`Simp.getSimprocs`), and so the heartbeats of code that names them.
-/

namespace Lean.Meta

/--
The theorems of `ext` in effect, read by key (`noteTreeKeyed`) rather than as a read of the whole state: the
discrimination-tree queries made of them (`DiscrTree.getMatch`, `getMatchWithExtra`, `getMatchLiberal`), the names they
are asked about (`isDeclToUnfold`, `isLemma`, `erase`, the erased set while rewriting) record what a compile saw of
them. For the simp tactic's own context only (`Lean.Elab.Tactic.mkSimpContextByKey`): any other look at the result's
fields (`lemmaNames`, `toUnfold`, `erased`, `pre`, `post`), or a listing of its trees, would go unrecorded, so other
readers use `getTheorems`.
-/
@[noinline] private def SimpExtension.getTheoremsByKey (ext : SimpExtension) : CoreM SimpTheorems :=
  -- usage precision: exact
  -- usage selector: loaded
  return noteTreeKeyed ext.ext.name (ext.getStateRaw (← getEnv))

/-- `getSimpTheorems`, read by key (`SimpExtension.getTheoremsByKey`): for the simp tactics' own context only
(`Lean.Elab.Tactic.mkSimpContextByKey`). A constant, like `getSimpTheorems`, so passing it allocates nothing. -/
private def getSimpTheoremsByKey : CoreM SimpTheorems :=
  simpExtension.getTheoremsByKey

namespace Simp

/-- The default simprocs, read by key (`noteTreeKeyed`), as `SimpExtension.getTheoremsByKey` reads simp theorems: for
the simp tactic's own context only. -/
@[noinline] private def getSimprocsByKey : CoreM Simprocs :=
  -- usage precision: exact
  -- usage selector: loaded
  return noteTreeKeyed simprocExtension.ext.name (simprocExtension.getStateRaw (← getEnv))

end Simp

/-! The simp sets' and the simprocs' adapters for the usage writer's `index` questions (`ModuleUsage.IndexFamily`,
S5a): they read a state raw, as the getters above do, from the extension state the writer hands them. -/

open ModuleUsage Simp

/-- The state in effect of a raw scoped extension state (the top of its stack). -/
unsafe def indexTopStateUnsafe {σ : Type} (raw : EnvExtensionState) : Option σ :=
  match (unsafeCast raw : ScopedEnvExtension.StateStack Unit Unit σ).stateStack with
  | top :: _ => some top.state
  | [] => none

private unsafe def simpFamilyUnsafe : IndexFamily where
  id := 1
  trie? raw t := (indexTopStateUnsafe (σ := SimpTheorems) raw).bind fun d =>
    if t == 0 then some (unsafeCast d.pre) else if t == 1 then some (unsafeCast d.post) else none
  valueEq? v := some (unsafeCast (unsafeCast v : SimpTheorem).proof)
  valueName v :=
    let t : SimpTheorem := unsafeCast v
    (t.origin.key, match t.origin with | .decl _ _ inv => inv | _ => false)
  rows e :=
    match (unsafeCast e : ScopedEnvExtension.Entry SimpEntry) with
    | .global se => (SimpEntry.indexRows se).map fun (kind, names, words) =>
      match se with
      | .thm t => { kind, names, words, target := unsafeCast t, eq? := some (unsafeCast t.proof) }
      | _ => { kind, names, words, target := unsafeCast se }
    | .scoped .. => #[]
  nameFacts? := some fun raw n _ => ((indexTopStateUnsafe (σ := SimpTheorems) raw).map (·.indexNameFacts n)).getD .absent

private unsafe def simprocFamilyUnsafe : IndexFamily where
  id := 2
  trie? raw t := (indexTopStateUnsafe (σ := Simprocs) raw).bind fun s =>
    if t == 0 then some (unsafeCast s.pre) else if t == 1 then some (unsafeCast s.post) else none
  valueTarget v := unsafeCast (unsafeCast v : SimprocEntry).toSimprocOLeanEntry
  valueEq? v := some (unsafeCast (unsafeCast v : SimprocEntry).declName)
  valueName v := ((unsafeCast v : SimprocEntry).declName, false)
  rows e :=
    match (unsafeCast e : ScopedEnvExtension.Entry SimprocOLeanEntry) with
    | .global se => (SimprocOLeanEntry.indexRows se).map fun (kind, names, words) =>
      { kind, names, words, target := unsafeCast se, eq? := some (unsafeCast se.declName) }
    | .scoped .. => #[]
  nameFacts? := some fun raw n _ => ((indexTopStateUnsafe (σ := Simprocs) raw).map (·.indexNameFacts n)).getD .absent
  builtinNames := do
    let b ← builtinSimprocDeclsRef.get
    return b.keys.fold (init := #[]) fun acc n _ => acc.push n
  runsCode? := some fun raw n =>
    ((indexTopStateUnsafe (σ := Simprocs) raw).map (·.simprocNames.contains n)).getD false

@[implemented_by simpFamilyUnsafe] private opaque simpFamily : IndexFamily
@[implemented_by simprocFamilyUnsafe] private opaque simprocFamily : IndexFamily

builtin_initialize
  registerIndexFamily simpFamily
  registerIndexFamily simprocFamily
end Lean.Meta
