import Lean
import Lake
import Std

/-!
Census of the seal (LINUX-2693). Lake never keeps a module whose import closure reaches a module of
`Lean.sealedDataModules` through `import all` (`Lake.Module.sealBreach?`). Two checks over every module of the
toolchain (`Init`, `Std`, `Lean`, `Lake`, all imported here) keep that sound:

1. **The list is complete.** S is the private declarations whose type or value mentions `SealedData` (or its
   implementation), closed under "a private declaration whose value mentions a member of S". Every member of S lies in
   a module of `sealedDataModules`. This check fails when a module that unseals is missing from the list: run without
   `Lean.Util.ModuleUsage`, it reports that module.
2. **Toolchain modules are exempt only while their public surface records.** Lake cannot mark a toolchain module it does
   not build, so every public declaration whose code calls a member of S must be a recording reader (the allowlist). A
   toolchain `Lean.*` module that `import all`s a sealed module and exposes a public raw reader fails this check.

Planted failures, in this file (outside every listed module): the private `plantedRaw` must be reported by check 1, and
the public `plantedPublic`, which calls it, by check 2.
-/

open Lean Elab Command

/-- A private declaration that unseals, outside every module of `sealedDataModules` (check 1's planted failure). -/
private def plantedRaw (_s : Lean.SealedData Nat) : Nat := 0

/-- A public declaration whose code calls an unsealing declaration (check 2's planted failure). -/
def plantedPublic (s : Lean.SealedData Nat) : Nat := plantedRaw s + 1

/-- The recording readers: public declarations that call a member of S and record what they read. -/
def recordingReaders : NameSet := [
  `Lean.EnvironmentHeader.moduleData, `Lean.EnvironmentHeader.moduleDataRaw, `Lean.ModuleData.entries,
  `Lean.ModuleData.withEntries, `Lean.Environment.allImportedConsts, `Lean.SealedData.mk].foldl (·.insert ·) {}

def valueOf? : ConstantInfo → Option Expr
  | .defnInfo v => some v.value
  | .opaqueInfo v => some v.value
  | _ => none

/-- `n` without its trailing internal components (`_lambda_1`, `_redArg`, `_spec`, ...): the declaration it belongs to. -/
partial def rootOf (n : Name) : Name :=
  match n with
  | .str p s => if s.startsWith "_" && !p.isAnonymous then rootOf p else n
  | .num p _ => rootOf p
  | .anonymous => n

def modOf (env : Environment) (n : Name) : Name :=
  match env.getModuleIdxFor? n with
  | some i => env.header.moduleNames[i.toNat]!
  | none => env.mainModule

/-- S: the private declarations that unseal (see the module docstring). -/
def unsealing (env : Environment) : NameSet := Id.run do
  let consts := env.constants.fold (init := #[]) fun acc n ci =>
    if isPrivateName n then acc.push (n, ci) else acc
  let seed (c : Name) := let u := (privateToUserName? c).getD c
    u == `Lean.SealedData || u == `Lean.SealedDataImpl
  let mut s : NameSet := {}
  for (n, ci) in consts do
    if ci.type.getUsedConstants.any seed || (valueOf? ci).any (·.getUsedConstants.any seed) then
      s := s.insert n
  let mut changed := true
  while changed do
    changed := false
    for (n, ci) in consts do
      if s.contains n then continue
      if (valueOf? ci).any (·.getUsedConstants.any s.contains) then
        s := s.insert n
        changed := true
  return s

/-- Check 1: the members of `s` that lie outside the modules of `list`, with their modules. -/
def check1 (env : Environment) (s : NameSet) (list : Array Name) : Array (Name × Name) := Id.run do
  let mut acc := #[]
  for n in s do
    let m := modOf env n
    unless list.contains m do acc := acc.push (n, m)
  return acc

/-- Check 2: the public declarations whose code calls a member of `s` and that are no recording reader. -/
def check2 (env : Environment) (s : NameSet) : Array (Name × Name) :=
  env.constants.fold (init := #[]) fun acc n ci =>
    if isPrivateName n || recordingReaders.contains (rootOf n) then acc
    else if (valueOf? ci).any (·.getUsedConstants.any s.contains) then acc.push (n, modOf env n) else acc

def showAll (xs : Array (Name × Name)) : String :=
  toString ((xs.map fun (n, m) => s!"{n} ({m})").qsort (· < ·)).toList

run_cmd do
  let env ← getEnv
  let roots := #[`Init, `Std, `Lean, `Lake].filter fun r => env.header.moduleNames.any (·.getRoot == r)
  IO.println s!"scanned toolchain roots: {roots}"
  let s := unsealing env
  let v1 := check1 env s sealedDataModules
  let planted1 := v1.any fun (n, m) => m == env.mainModule && privateToUserName? n == some `plantedRaw
  IO.println s!"check 1 (the list is complete): planted plantedRaw reported: {planted1}; \
    other modules: {showAll (v1.filter (·.2 != env.mainModule))}"
  let without := sealedDataModules.filter (· != `Lean.Util.ModuleUsage)
  let v1' := check1 env s without
  IO.println s!"check 1 without Lean.Util.ModuleUsage in the list: reports Lean.Util.ModuleUsage: \
    {v1'.any (·.2 == `Lean.Util.ModuleUsage)}"
  let v2 := check2 env s
  IO.println s!"check 2 (public callers are recording readers): planted plantedPublic reported: \
    {v2.any (·.1 == `plantedPublic)}; others: {showAll (v2.filter (·.1 != `plantedPublic))}"
