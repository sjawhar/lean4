import Lean
import Lake
import Std

/-!
Census of the seal (LINUX-2693). Lake never keeps a module whose import closure reaches a module of
`Lean.sealedDataModules` through `import all` (`Lake.Module.sealBreach?`). Four checks over **every module the toolchain
ships** keep that sound. The modules are the `.olean` files of the toolchain's `lib/lean`, not a list of prefixes: each
top-level module (a root: `Init`, `Std`, `Lean`, `Lake`, `LakeMain`, `LeanChecker`, `LeanExport`, `LeanIR`, `Leanc`, and
any other) is imported in an environment of its own, then any module no root reaches. The census fails loudly when it
finds no module, misses one of those nine roots, or leaves a module unscanned, and it prints the roots it found, so a new
root shows up in its output.

S is the private declarations that unseal: those whose type or value mentions `SealedData` (or its implementation), and
the private natives (`@[extern]` or `@[implemented_by]`) whose type mentions a sealed type (`SealedData`,
`ImportedConsts`, `ModuleData`, `EnvironmentHeader`), closed under "a private declaration whose value mentions a member
of S, or whose `implemented_by` target is one".

1. **The list is complete.** Every member of S lies in a module of `sealedDataModules`. This check fails when a module
   that unseals is missing from the list: run without `Lean.Util.ModuleUsage`, it reports that module.
2. **Toolchain modules are exempt only while their public surface records.** Lake cannot mark a toolchain module it does
   not build, so every public declaration whose code calls a member of S, or whose `implemented_by` target is one, must
   be in `allowed`, with its reason. A toolchain module that `import all`s a sealed module and exposes a public raw
   reader fails this check.
3. **The list is closed under `import all`.** The loader passes private access along a chain of `import all` edges, so
   every shipped module whose header `import all`s a listed module must be listed too. Run without `Lean.Attributes`
   (which `import all`s `Lean.Environment`), it reports that module.
4. **Public natives over a sealed type are inventoried.** Every public `@[extern]` or `@[implemented_by]` declaration
   whose type mentions a sealed type is in `allowed`, with its reason: C code is not visible to checks 1 and 2.

Not covered: what C code reads through an `Environment` or `Kernel.Environment` argument, and reading a module's data
from its `.olean` file (`readModuleData`, `CompactedRegion.read`), which is outside the cutoff's guarantee as
`include_str` is.

Planted failures, in this file (outside every listed module), one for each rule: the private `plantedRaw` (check 1),
the private native `plantedPrivateNative` (check 1, through the native seed), the public `plantedPublic`, which calls
`plantedRaw` (check 2), the public `plantedOpaque`, implemented by an unsealing declaration (check 2, through the
`implemented_by` edge alone), the module `Planted.Forwarder`, an `import all` edge into the list that is added to the
scanned edges (check 3), and the public native `plantedNative` (check 4).
-/

open Lean Elab Command

/-- A private declaration that unseals, outside every module of `sealedDataModules` (check 1's planted failure). -/
private def plantedRaw (_s : Lean.SealedData Nat) : Nat := 0

/-- A public declaration whose code calls an unsealing declaration (check 2's planted failure). -/
def plantedPublic (s : Lean.SealedData Nat) : Nat := plantedRaw s + 1

/-- A private native over a sealed type (check 1's planted failure through the native seed). -/
@[extern "lean_census_planted_private_native"]
private opaque plantedPrivateNative : Lean.ImportedConsts Unit → Nat

/-- A private unsealing declaration whose type mentions no sealed type. -/
private def plantedRawNat (n : Nat) : Nat := plantedRaw (Lean.SealedData.mk n)

/-- A public declaration linked to an unsealing one by its `implemented_by` edge alone (check 2's planted failure). -/
@[implemented_by plantedRawNat]
opaque plantedOpaque : Nat → Nat

/-- A public native over a sealed type (check 4's planted failure). -/
@[extern "lean_census_planted_native"]
opaque plantedNative : Lean.SealedData Nat → Nat

-- census:shared:begin (the scan copies this part into each subprocess)
/--
The public declarations allowed to call an unsealing declaration (a member of S), each with why it passes no imported
data past the seal without a record: the record call it makes, or that it reads nothing out of the seal (it builds a
sealed value, transforms a view into a view, or is an eliminator that hands on a still-sealed value). File:line at the
commit that last changed this list. A public caller outside this list fails check 2; a caller that reads without recording is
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
  (`Lean.ImportedConsts.find?, "records noteFound, ConstTrie.lean:574-575"),
  (`Lean.ImportedConsts.foldlM, "records noteFoundAll, ConstTrie.lean:769-770"),
  (`Lean.ImportedConsts.containsResolvedNative, "native (ConstTrie.lean:586-587), which records lean_usage_note_resolved before the lookup, const_cache.cpp:526-527"),
  (`Lean.ImportedConsts.containsResolved, "is containsResolvedNative or containsResolvedImpl, both recording noteResolved, ConstTrie.lean:594-596 and 583"),
  (`Lean.ImportedConsts.findConstCached?, "calls findEntryCached? (ConstTrie.lean:496-497), whose native records lean_usage_record_found before the lookup, const_cache.cpp:514-515"),
  (`Lean.Environment.findImportedRaw?, "calls findEntryCached? (Environment.lean:2180-2181), whose native records lean_usage_record_found before the lookup, const_cache.cpp:514-515"),
  (`Lean.Kernel.Environment.getModuleIdxFor?, "records noteResolved around modIdxCached?, Environment.lean:374-375"),
  -- public natives over a sealed type (check 4)
  (`Lean.ImportedConsts.dropCache, "native (ConstTrie.lean:395-396): empties the root's cache field in place and returns Unit, reading nothing, const_cache.cpp:605-611"),
  -- builders and transformers: they read nothing out of the seal
  (`Lean.ModuleData.withEntries, "seals new entries (`.mk`), Environment.lean:172-173"),
  (`Lean.SealedData.mk, "seals a value, ConstTrie.lean:259-260"),
  (`Lean.mkEmptyEnvironment, "builds an empty header, Environment.lean:2194-2203"),
  (`Lean.finalizeImport, "the loader: seals the loaded module data (`moduleDataSealed := .mk moduleData`), Environment.lean:3389"),
  (`Lean.Environment.setMainModule, "copies the header with another mainModule, Environment.lean:1531-1533"),
  (`Lean.Kernel.Environment._private_1, "the default header (`private_decl% {}`, Environment.lean:332), with moduleDataSealed := .mk #[] (Environment.lean:227)"),
  (`Lean.ImportedConsts.empty, "builds the empty view, ConstTrie.lean:358"),
  (`Lean.ImportedConsts.mkMerged, "builds a view from views, ConstTrie.lean:381"),
  (`Lean.ImportedConsts.withCache, "wraps a view's root in a cached root, ConstTrie.lean:387"),
  (`Lean.ImportedConsts.mergeModuleTreesLazy, "builds a view from module trees (the loader), ConstTrie.lean:704"),
  (`Lean.ImportedConsts.modifyAt, "replaces a subview, returning a view, ConstTrie.lean:732"),
  (`Lean.ImportedConsts.forceExpanded, "forces lazy nodes, returning a view, ConstTrie.lean:750"),
  -- eliminators: they hand on the field's `SealedData` value, still sealed (`SealedData.get` stays private)
  (`Lean.EnvironmentHeader.casesOn, "eliminator of EnvironmentHeader (Environment.lean:184): moduleDataSealed stays sealed"),
  (`Lean.EnvironmentHeader.recOn, "eliminator of EnvironmentHeader (Environment.lean:184): moduleDataSealed stays sealed"),
  (`Lean.ImportedConsts.casesOn, "eliminator of ImportedConsts (ConstTrie.lean:346): root stays sealed"),
  (`Lean.ImportedConsts.recOn, "eliminator of ImportedConsts (ConstTrie.lean:346): root stays sealed"),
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

/-- The sealed types: a native whose type mentions one can read under the seal. -/
def sealedTypes : List Name := [`Lean.SealedData, `Lean.SealedDataImpl, `Lean.ImportedConsts, `Lean.ModuleData,
  `Lean.EnvironmentHeader]

def mentionsSealedType (e : Expr) : Bool :=
  e.getUsedConstants.any fun c => sealedTypes.contains ((privateToUserName? c).getD c)

/-- Whether `n` is a native: an `@[extern]` declaration or one with an `@[implemented_by]` target. -/
def isNative (env : Environment) (n : Name) : Bool :=
  (getExternAttrData? env n).isSome || (Compiler.getImplementedBy? env n).isSome

/-- S: the private declarations that unseal (see the module docstring). -/
def unsealing (env : Environment) : NameSet := Id.run do
  let consts := env.constants.fold (init := #[]) fun acc n ci =>
    if isPrivateName n then acc.push (n, ci) else acc
  let seed (c : Name) := let u := (privateToUserName? c).getD c
    u == `Lean.SealedData || u == `Lean.SealedDataImpl
  let mut s : NameSet := {}
  for (n, ci) in consts do
    if ci.type.getUsedConstants.any seed || (valueOf? ci).any (·.getUsedConstants.any seed) ||
        (isNative env n && mentionsSealedType ci.type) then
      s := s.insert n
  let mut changed := true
  while changed do
    changed := false
    for (n, ci) in consts do
      if s.contains n then continue
      if (valueOf? ci).any (·.getUsedConstants.any s.contains) ||
          (Compiler.getImplementedBy? env n).any s.contains then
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

def isAllowed (env : Environment) (n : Name) : Bool :=
  allowedNames.contains n || allowedIn.any (fun (a, am, _) => a == n && am == modOf env n)

/-- Check 2: the public declarations whose code calls a member of `s`, or whose `implemented_by` target is one, and
that are not allowed. -/
def check2 (env : Environment) (s : NameSet) : Array (Name × Name) :=
  env.constants.fold (init := #[]) fun acc n ci =>
    if isPrivateName n || isAllowed env n then acc
    else if (valueOf? ci).any (·.getUsedConstants.any s.contains) ||
        (Compiler.getImplementedBy? env n).any s.contains then acc.push (n, modOf env n)
    else acc

/-- Check 3: the `import all` edges `(m, t)` into the list from a module outside it. -/
def check3 (edges : Array (String × String)) (list : Array Name) : Array String :=
  let names := list.map toString
  edges.filterMap fun (m, t) => if names.contains t && !names.contains m then some s!"{m} (import all {t})" else none

/-- Check 4: the public natives whose type mentions a sealed type and that are not allowed. -/
def check4 (env : Environment) : Array (Name × Name) :=
  env.constants.fold (init := #[]) fun acc n ci =>
    if isPrivateName n || isAllowed env n then acc
    else if isNative env n && mentionsSealedType ci.type then acc.push (n, modOf env n)
    else acc

def fmt (xs : Array (Name × Name)) : Array String := xs.map fun (n, m) => s!"{n} ({m})"

/-- The census lines of the environment `env`: one per finding of checks 1, 2 and 4 (and of check 1 without
`Lean.Util.ModuleUsage` in the list), one per loaded module and one per `import all` edge of a loaded module's header. -/
def report (env : Environment) : IO Unit := do
  let s := unsealing env
  for x in fmt (check1 env s sealedDataModules) do IO.println s!"C1 {x}"
  for x in fmt (check1 env s (sealedDataModules.filter (· != `Lean.Util.ModuleUsage))) do IO.println s!"C1W {x}"
  for x in fmt (check2 env s) do IO.println s!"C2 {x}"
  for x in fmt (check4 env) do IO.println s!"C4 {x}"
  let mds := env.header.moduleData
  for i in [0:env.header.moduleNames.size] do
    let m := env.header.moduleNames[i]!
    IO.println s!"LOADED {m}"
    let some md := mds[i]? | continue
    for imp in md.imports do
      if imp.importAll then IO.println s!"EDGE {m} {imp.module}"
-- census:shared:end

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

def dedup (xs : Array String) : Array String :=
  (xs.foldl (fun (s : Std.HashSet String) x => s.insert x) {}).toArray.qsort (· < ·)

/-- The lines of `report` for an environment that imports `mods` (with `Lean` and `Std`, for the census code), from a
`lean` process of its own: an import frees its compacted regions at the end, while process-global lookup caches may
still point into them, so the scans do not share a process. -/
def scanIn (lean : String) (dir : System.FilePath) (shared : String) (tag : String) (mods : Array Name) :
    IO (Array String) := do
  let imports := (#[`Lean, `Std] ++ mods).foldl (fun (a : Array Name) m => if a.contains m then a else a.push m) #[]
  let file := dir / s!"Census{tag}.lean"
  IO.FS.writeFile file <| String.join (imports.toList.map (s!"import {·}\n")) ++
    "open Lean Elab Command\n" ++ shared ++ "\nrun_cmd do report (← getEnv)\n"
  let out ← IO.Process.output { cmd := lean, args := #[file.toString] }
  unless out.exitCode == 0 do
    throw <| IO.userError s!"census: the scan of {mods} failed (exit {out.exitCode}):\n{out.stdout}\n{out.stderr}"
  return (out.stdout.splitOn "\n").toArray

/-- What the scan of the shipped modules found. -/
structure Scan where
  roots : Array String := #[]
  allScanned : Bool := false
  lines : Array String := #[]

def Scan.get (o : Scan) (tag : String) : Array String :=
  dedup <| o.lines.filterMap fun l => if l.startsWith (tag ++ " ") then some (l.drop (tag.length + 1)) else none

/-- Scans each root of the toolchain, then each module no root reaches, in a `lean` process of its own. -/
def scan (shared : String) : IO Scan := do
  let mods ← shippedModules
  if mods.isEmpty then throw <| IO.userError "census: no module found in the toolchain's lib/lean"
  let roots := (mods.filter (·.isAtomic)).qsort (toString · < toString ·)
  for r in expectedRoots do
    unless roots.contains r do throw <| IO.userError s!"census: the toolchain's lib/lean has no root {r}"
  let lean := (← IO.appPath).toString
  let dir : System.FilePath := "sealedDataCensus.tmp"
  if ← dir.pathExists then IO.FS.removeDirAll dir
  IO.FS.createDirAll dir
  let mut lines := #[]
  for r in roots do
    lines := lines ++ (← scanIn lean dir shared (toString r) #[r])
  let loaded (ls : Array String) : Std.HashSet String :=
    ls.foldl (fun s l => if l.startsWith "LOADED " then s.insert (l.drop 7) else s) {}
  let mut seen := loaded lines
  let mut i := 0
  for m in mods do
    unless seen.contains (toString m) do
      i := i + 1
      let ls ← scanIn lean dir shared s!"Unreached{i}" #[m]
      lines := lines ++ ls
      seen := loaded lines
  IO.FS.removeDirAll dir
  return { roots := roots.map toString, allScanned := mods.all (seen.contains <| toString ·), lines }

run_cmd do
  let src ← IO.FS.readFile (← getFileName)
  -- the markers, built so that this code does not contain them
  let (beginMark, endMark) := ("-- census:" ++ "shared:begin", "-- census:" ++ "shared:end")
  let parts := src.splitOn beginMark
  unless parts.length == 2 do throwError "census: {← getFileName} needs one shared part"
  let some shared := ((parts[1]!).splitOn endMark).head? | throwError "census: the shared part has no end"
  let o ← scan shared
  IO.println s!"toolchain roots: {o.roots.toList}"
  IO.println s!"every shipped module scanned: {o.allScanned}"
  let edges := (o.get "EDGE").filterMap fun l => match l.splitOn " " with
    | [m, t] => some (m, t)
    | _ => none
  IO.println s!"import all edges scanned: {decide (edges.size > 0)}"
  -- the planted failures are in this file, so checks 1, 2 and 4 also run on this file's environment
  let env ← getEnv
  let s := unsealing env
  let here := check1 env s sealedDataModules
  let isPlanted (u : Name) (n : Name) := n == u || privateToUserName? n == some u
  let planted1 := here.any fun (n, m) => m == env.mainModule && isPlanted `plantedRaw n
  let planted1n := here.any fun (n, m) => m == env.mainModule && isPlanted `plantedPrivateNative n
  IO.println s!"check 1 (the list is complete): planted plantedRaw reported: {planted1}; planted native \
    plantedPrivateNative reported: {planted1n}; other modules: {(o.get "C1").toList}"
  IO.println s!"check 1 without Lean.Util.ModuleUsage in the list: reports Lean.Util.ModuleUsage: \
    {(o.get "C1W").any (·.endsWith "(Lean.Util.ModuleUsage)")}"
  let v2 := check2 env s
  IO.println s!"check 2 (public callers are allowed readers): planted plantedPublic reported: \
    {v2.any (·.1 == `plantedPublic)}; planted implemented_by plantedOpaque reported: {v2.any (·.1 == `plantedOpaque)}; \
    others: {(o.get "C2").toList}"
  let planted3 := (check3 #[("Planted.Forwarder", "Lean.Environment")] sealedDataModules).size == 1
  IO.println s!"check 3 (the list is closed under import all): planted Planted.Forwarder reported: {planted3}; \
    others: {(dedup (check3 edges sealedDataModules)).toList}"
  let without3 := sealedDataModules.filter (· != `Lean.Attributes)
  IO.println s!"check 3 without Lean.Attributes in the list: reports Lean.Attributes: \
    {(check3 edges without3).any (·.startsWith "Lean.Attributes ")}"
  IO.println s!"check 4 (public natives over sealed types are allowed): planted plantedNative reported: \
    {(check4 env).any (·.1 == `plantedNative)}; others: {(o.get "C4").toList}"
