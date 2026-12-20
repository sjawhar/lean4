import Lean
import Lake
import Std

/-!
Census of the seal (LINUX-2693). Lake never keeps a module whose import closure reaches a module of
`Lean.sealedDataModules` through `import all` (`Lake.Module.sealBreach?`). Two checks over **every module the toolchain
ships** keep that sound. The modules are the `.olean` files of the toolchain's `lib/lean`, not a list of prefixes: each
top-level module (a root: `Init`, `Std`, `Lean`, `Lake`, `LakeMain`, `LeanChecker`, `LeanExport`, `LeanIR`, `Leanc`, and
any other) is imported in an environment of its own, then any module no root reaches. The census fails loudly when it
finds no module, misses one of those nine roots, or leaves a module unscanned, and it prints the roots it found, so a new
root shows up in its output.

1. **The list is complete.** S is the private declarations whose type or value mentions `SealedData` (or its
   implementation), closed under "a private declaration whose value mentions a member of S". Every member of S lies in
   a module of `sealedDataModules`. This check fails when a module that unseals is missing from the list: run without
   `Lean.Util.ModuleUsage`, it reports that module.
2. **Toolchain modules are exempt only while their public surface records.** Lake cannot mark a toolchain module it does
   not build, so every public declaration whose code calls a member of S must be in `allowed`, with its reason. A
   toolchain module that `import all`s a sealed module and exposes a public raw reader fails this check.

Planted failures, in this file (outside every listed module): the private `plantedRaw` must be reported by check 1, and
the public `plantedPublic`, which calls it, by check 2.
-/

open Lean Elab Command

/-- A private declaration that unseals, outside every module of `sealedDataModules` (check 1's planted failure). -/
private def plantedRaw (_s : Lean.SealedData Nat) : Nat := 0

/-- A public declaration whose code calls an unsealing declaration (check 2's planted failure). -/
def plantedPublic (s : Lean.SealedData Nat) : Nat := plantedRaw s + 1

/--
The public declarations allowed to call an unsealing declaration (a member of S), each with why it passes no imported
data past the seal without a record: the record call it makes, or that it reads nothing out of the seal (it builds a
sealed value, transforms a view into a view, or is an eliminator that hands on a still-sealed value). File:line at the
commit that added this test. A public caller outside this list fails check 2; a caller that reads without recording is
a defect to fix, not an entry here.
-/
def allowed : List (Name × String) := [
  -- recording readers
  (`Lean.EnvironmentHeader.moduleData, "records noteUsageHeaders and noteFoundAll, Environment.lean:233-234"),
  (`Lean.EnvironmentHeader.moduleDataRaw, "is `moduleData`, Environment.lean:238-239"),
  (`Lean.ModuleData.entries, "records noteModuleEntries, Environment.lean:168-169"),
  (`Lean.Environment.allImportedConsts, "records noteFoundAll, Environment.lean:336-337"),
  (`Lean.Environment.const2ModIdx, "records noteAllResolved, Environment.lean:1137-1140"),
  (`Lean.Environment.getKernelDeclarersIfOther?, "records noteResolved, Environment.lean:2151-2154"),
  (`Lean.ImportedConsts.find?, "records noteFound, ConstTrie.lean:557-558"),
  (`Lean.ImportedConsts.foldlM, "records noteFoundAll, ConstTrie.lean:752-753"),
  (`Lean.ImportedConsts.containsResolvedNative, "native code of containsResolvedImpl, which records noteResolved, ConstTrie.lean:564-571"),
  (`Lean.ImportedConsts.containsResolved, "is containsResolvedNative or containsResolvedImpl, both recording noteResolved, ConstTrie.lean:577-579"),
  -- builders and transformers: they read nothing out of the seal
  (`Lean.ModuleData.withEntries, "seals new entries (`.mk`), Environment.lean:172-173"),
  (`Lean.SealedData.mk, "seals a value, ConstTrie.lean:259-260"),
  (`Lean.mkEmptyEnvironment, "builds an empty header, Environment.lean:2194-2203"),
  (`Lean.finalizeImport, "the loader: seals the loaded module data (`moduleDataSealed := .mk moduleData`), Environment.lean:3389"),
  (`Lean.Environment.setMainModule, "copies the header with another mainModule, Environment.lean:1531-1533"),
  (`Lean.Kernel.Environment._private_1, "the default header (`private_decl% {}`, Environment.lean:332), with moduleDataSealed := .mk #[] (Environment.lean:227)"),
  (`Lean.ImportedConsts.empty, "builds the empty view, ConstTrie.lean:341"),
  (`Lean.ImportedConsts.mkMerged, "builds a view from views, ConstTrie.lean:364-367"),
  (`Lean.ImportedConsts.withCache, "wraps a view's root in a cached root, ConstTrie.lean:370-371"),
  (`Lean.ImportedConsts.mergeModuleTreesLazy, "builds a view from module trees (the loader), ConstTrie.lean:687-689"),
  (`Lean.ImportedConsts.modifyAt, "replaces a subview, returning a view, ConstTrie.lean:715-717"),
  (`Lean.ImportedConsts.forceExpanded, "forces lazy nodes, returning a view, ConstTrie.lean:733-734"),
  -- eliminators: they hand on the field's `SealedData` value, still sealed (`SealedData.get` stays private)
  (`Lean.EnvironmentHeader.casesOn, "eliminator of EnvironmentHeader (Environment.lean:184): moduleDataSealed stays sealed"),
  (`Lean.EnvironmentHeader.recOn, "eliminator of EnvironmentHeader (Environment.lean:184): moduleDataSealed stays sealed"),
  (`Lean.ImportedConsts.casesOn, "eliminator of ImportedConsts (ConstTrie.lean:329-331): root stays sealed"),
  (`Lean.ImportedConsts.recOn, "eliminator of ImportedConsts (ConstTrie.lean:329-331): root stays sealed"),
  -- the usage writer itself
  (`Lean.ModuleUsage.writeUsage, "the usage writer: it returns `IO Unit` (ModuleUsage.lean:1532-1534), and its only \
    outputs are the files it writes, `.resolved`, `.bodyreads` and `.usage` (ModuleUsage.lean:1587, 1637-1638), after \
    it snapshots the recorded reads (ReadSnapshot.take, :1536). Reading such a file back at elaboration is outside the \
    cutoff's guarantee, as `include_str` or reading an `.olean` directly is")]

def allowedNames : NameSet := allowed.foldl (fun s (n, _) => s.insert n) {}

/-- Public callers allowed in one module only (a name such as `main` that several shipped roots declare), with the
module and the reason. -/
def allowedIn : List (Name × Name × String) := []

def valueOf? : ConstantInfo → Option Expr
  | .defnInfo v => some v.value
  | .opaqueInfo v => some v.value
  | _ => none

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

/-- Check 2: the public declarations whose code calls a member of `s` and that are not in `allowed`. -/
def check2 (env : Environment) (s : NameSet) : Array (Name × Name) :=
  env.constants.fold (init := #[]) fun acc n ci =>
    if isPrivateName n then acc
    else
      let m := modOf env n
      if allowedNames.contains n || allowedIn.any (fun (a, am, _) => a == n && am == m) then acc
      else if (valueOf? ci).any (·.getUsedConstants.any s.contains) then acc.push (n, m) else acc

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

/-- What the scan of the shipped modules found: names as strings, since they outlive the imported environments. -/
structure Scan where
  roots : Array String := #[]
  allScanned : Bool := false
  check1 : Array String := #[]
  check1Without : Array String := #[]
  check2 : Array String := #[]

def fmt (xs : Array (Name × Name)) : Array String := xs.map fun (n, m) => s!"{n} ({m})"

/-- Imports each root of the toolchain, then each module no root reaches, in an environment of its own, and runs both
checks there. -/
unsafe def scanImpl : IO Scan := do
  let mods ← shippedModules
  if mods.isEmpty then throw <| IO.userError "census: no module found in the toolchain's lib/lean"
  let roots := (mods.filter (·.isAtomic)).qsort (toString · < toString ·)
  for r in expectedRoots do
    unless roots.contains r do throw <| IO.userError s!"census: the toolchain's lib/lean has no root {r}"
  let out ← IO.mkRef ({} : Scan)
  let loaded ← IO.mkRef ({} : Std.HashSet String)
  let without := sealedDataModules.filter (· != `Lean.Util.ModuleUsage)
  let scanOne (m : Name) : IO Unit :=
    withImportModules #[{ module := m }] {} fun env => do
      loaded.modify fun l => env.header.moduleNames.foldl (fun l n => l.insert (toString n)) l
      let s := unsealing env
      let v1 := fmt (check1 env s sealedDataModules)
      let v1' := fmt (check1 env s without)
      let v2 := fmt (check2 env s)
      out.modify fun o => { o with check1 := o.check1 ++ v1, check1Without := o.check1Without ++ v1',
        check2 := o.check2 ++ v2 }
  for r in roots do scanOne r
  for m in mods do
    unless (← loaded.get).contains (toString m) do scanOne m
  let l ← loaded.get
  let dedup (xs : Array String) := (xs.foldl (fun (s : Std.HashSet String) x => s.insert x) {}).toArray.qsort (· < ·)
  let o ← out.get
  return { roots := roots.map toString, allScanned := mods.all (l.contains <| toString ·),
           check1 := dedup o.check1, check1Without := dedup o.check1Without, check2 := dedup o.check2 }

@[implemented_by scanImpl] opaque scan : IO Scan

run_cmd do
  let o ← scan
  IO.println s!"toolchain roots: {o.roots.toList}"
  IO.println s!"every shipped module scanned: {o.allScanned}"
  -- the planted failures are in this file, so the checks also run on this file's environment
  let env ← getEnv
  let s := unsealing env
  let planted1 := (check1 env s sealedDataModules).any fun (n, m) =>
    m == env.mainModule && privateToUserName? n == some `plantedRaw
  IO.println s!"check 1 (the list is complete): planted plantedRaw reported: {planted1}; \
    other modules: {o.check1.toList}"
  IO.println s!"check 1 without Lean.Util.ModuleUsage in the list: reports Lean.Util.ModuleUsage: \
    {o.check1Without.any (·.endsWith "(Lean.Util.ModuleUsage)")}"
  let planted2 := (check2 env s).any (·.1 == `plantedPublic)
  IO.println s!"check 2 (public callers are recording readers): planted plantedPublic reported: {planted2}; \
    others: {o.check2.toList}"
