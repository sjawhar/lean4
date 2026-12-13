module

import Lean
import Lake.CLI.Resident.Keep

/-!
LINUX-2856, `residentInventory`'s `eraseStartJobs`: a drain inside a build takes a kept key out of the build's store
only while the store's job for it is the one that the store held at the build's start, so that a drain that read the
key unreached takes out no job that the build created after that read. `lean --run Erase.lean`, in `lake env`, calls
`Lake.Resident.eraseStartJobs` on one key three times and reads the store it returns: with the start's job in the
store, the key leaves the store and is reported; with another job for the key, that job stays and the key is not
reported; with the key absent, the store stays empty and nothing is reported. The function, the keys' hash and their
equality are looked up by name in an environment that imports Lake's modules again with their code, since this file's
own imports carry no code of Lake's functions that `lean --run` can call; so this script also runs, and fails, before
the function exists. It prints one `FAIL:` line for each failed check and exits 1 where there is one.
-/

public section

open Lean Lake

namespace ResidentErase

private abbrev Erase := BuildStore → BuildStore → Array BuildKey → BuildStore × Array BuildKey

private unsafe def evalUnsafe (α : Type) (env : Environment) (name : Name) : IO α :=
  IO.ofExcept <| env.evalConst α {} name (checkMeta := false)

@[implemented_by evalUnsafe]
private opaque evalIn (α : Type) (env : Environment) (name : Name) : IO α

-- Built from constructors alone: `BuildTrace.nil` and the structures' defaults are Lake's code
private def nilTrace : BuildTrace :=
  { caption := "<nil>", inputs := #[], hash := ⟨1723⟩, mtime := (⟨0, 0⟩ : IO.FS.SystemTime) }

private def state : JobState :=
  { log := ⟨#[]⟩, action := .unknown, wantsRebuild := false, canceled := false, trace := nilTrace, buildTime := 0,
    slotPrio := .max, slotWait := 0, built := false }

-- A job of its own task, with a kind built from its constructor (`OptDataKind.anonymous` is Lake's code). The compiler
-- makes `Task.pure` of a closed term one shared object, so each job's task comes from `BaseIO.asTask`.
private unsafe def jobUnsafe (key : BuildKey) (caption : String) : BaseIO (Job (BuildData key)) := do
  let task ← BaseIO.asTask (pure (.ok () state : JobResult Unit))
  let kind : OptDataKind Unit :=
    { name := .anonymous, wf := fun h => by simp [Name.isAnonymous_iff_eq_anonymous] at h }
  return unsafeCast ({ task, kind, caption } : Job Unit)

@[implemented_by jobUnsafe]
private opaque job (key : BuildKey) (caption : String) : BaseIO (Job (BuildData key))

-- The keys' hash and equality as functions, so that no instance of them but Lake's enters this file's stores
private def hashIn (env : Environment) : IO (BuildKey → UInt64) := do
  let inst ← evalIn (Hashable BuildKey) env `Lake.instHashableBuildKey
  return inst.hash

private def eqIn (env : Environment) : IO (BuildKey → BuildKey → Bool) := do
  let inst ← evalIn (DecidableEq BuildKey) env `Lake.instDecidableEqBuildKey
  return fun a b => @decide (a = b) (inst a b)

-- Whether the store's one entry has the task object of `j`, as `Lake.Resident.sameTask` compares jobs
private unsafe def holdsUnsafe {key : BuildKey} (s : BuildStore) (j : Job (BuildData key)) : Bool :=
  match s.root with
  | .leaf _ _ v => ptrAddrUnsafe v.task == ptrAddrUnsafe j.task
  | _ => false

@[implemented_by holdsUnsafe]
private opaque holds {key : BuildKey} (s : BuildStore) (j : Job (BuildData key)) : Bool

private def check (fails : IO.Ref Nat) (ok : Bool) (message : String) : IO Unit := do
  unless ok do
    IO.println s!"FAIL: residentInventory eraseStartJobs: {message}"
    fails.modify (· + 1)

end ResidentErase

open ResidentErase in
def main : IO UInt32 := do
  let env ← importModules #[{ module := `Lake.CLI.Resident.Keep }] {}
  unless env.contains `Lake.Resident.eraseStartJobs do
    IO.println "FAIL: residentInventory eraseStartJobs: Lake.Resident.eraseStartJobs is missing"
    return 1
  let erase ← evalIn Erase env `Lake.Resident.eraseStartJobs
  let hashKey ← hashIn env
  let eq ← eqIn env
  let fails ← IO.mkRef 0
  let key := BuildKey.packageTarget `p `t
  let kept ← job key "the start's job"
  let created ← job key "a job the build created"
  let store (j : Job (BuildData key)) : BuildStore := ⟨.leaf (hashKey key) key j⟩
  let empty : BuildStore := ⟨.empty⟩
  let (afterKept, erased) := erase (store kept) (store kept) #[key]
  check fails (erased.size == 1 && erased.all (eq · key)) "with the start's job in the store, the key is not reported"
  check fails (afterKept.root matches .empty) "with the start's job in the store, the key stays in the store"
  let (afterCreated, erased) := erase (store kept) (store created) #[key]
  check fails erased.isEmpty "with another job for the key, the key is reported"
  check fails (holds afterCreated created) "with another job for the key, that job leaves the store"
  let (afterAbsent, erased) := erase (store kept) empty #[key]
  check fails erased.isEmpty "with the key absent, the key is reported"
  check fails (afterAbsent.root matches .empty) "with the key absent, the store gains an entry"
  let n ← fails.get
  IO.println s!"residentInventory eraseStartJobs: {n} failures"
  return if n == 0 then 0 else 1

end
