import Lake

/-!
LINUX-3839: L remains the first publisher when K returns L's task unchanged; a hit must not target K.
The bare target declarations preserve the returned task instead of mapping it at registration.
Fetches are unsynchronized so this control requires no observation of a reservation or join.
-/

open Lean Lake DSL

package storeOnceAlias

abbrev bareTarget (α) (pkgName name : Name)
    [FormatQuery α] [FamilyDef (CustomData pkgName) name α]
    (f : NPackage pkgName → FetchM (Job α)) : TargetDecl :=
  let cfg := mkTargetJobConfig f
  .mk (.mk pkgName name .anonymous (.mk cfg) (by simp [Name.isAnonymous_iff_eq_anonymous])) rfl

def fetchOpaque (pkg : Package) (name : Name) : FetchM OpaqueJob := do
  let info := pkg.target name
  let job : Job (BuildData info.key) ← info.fetch
  return job.toOpaque

family_def l : CustomOut (__name__, `l) := Unit
abbrev l := bareTarget Unit __name__ `l fun _ =>
  Job.async (prio := .dedicated) do IO.sleep 10
@[«target»] def lDecl : ConfigDecl := l.toConfigDecl

family_def m : CustomOut (__name__, `m) := Unit
abbrev m := bareTarget Unit __name__ `m fun pkg =>
  Job.async (prio := .dedicated) do
    discard (← fetchOpaque pkg `w).await
@[«target»] def mDecl : ConfigDecl := m.toConfigDecl

family_def k : CustomOut (__name__, `k) := Unit
abbrev k := bareTarget Unit __name__ `k fun _ => do
  discard <| m.fetch
  let job ← l.fetch
  IO.println "alias K returns L unchanged"
  return job
@[«target»] def kDecl : ConfigDecl := k.toConfigDecl

family_def w : CustomOut (__name__, `w) := Unit
abbrev w := bareTarget Unit __name__ `w fun _ => do
  discard <| l.fetch
  return .pure ()
@[«target»] def wDecl : ConfigDecl := w.toConfigDecl

target aliasedJob : Unit := do
  let jl ← l.fetch
  let jm ← m.fetch
  let jk ← k.fetch
  let jw : Job Unit ← Job.async (prio := .dedicated) do discard (← w.fetch).await
  discard jl.await
  discard jm.await
  discard jk.await
  discard jw.await
  IO.println "aliasedJob: success"
  return .pure ()
