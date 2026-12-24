/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Facets
public import Lake.Build.Fetch
public import Lake.Config.InstallPath
import Lean.Util.ToolchainDigest

/-! # The toolchain's modules in a module's trace

A module's trace covers what it imports from packages by their outputs' traces, and what it imports from the toolchain
by `BuildContext.leanTrace`, the toolchain's stamp (`Env.toolchainStamp`). The stamp is the first 40 hex digits of
`compilerDigest`, which covers the compiler and the core modules `Init`, `Std` and `Lean` and nothing of Lake
(`doc/dev/usage-trace.md`, C3), so that a change to Lake alone keeps every trace the compiler alone determines. A module
whose import closure holds a toolchain module outside the compiler (`Lake`, `LeanChecker`, `LeanExport`, `LeanIR`,
`Leanc` and their submodules) loads files the stamp does not cover. So the import traces of each module that imports
one also hold `BuildContext.toolchainModulesTrace`, the exact SHA-256 of the files of every such module
(`addToolchainImport`), and every importer takes them with the rest of its imports' traces, transitively.
-/

open System Lean

namespace Lake

/-- Whether `mod` is one of the compiler's modules (C3): `Init`, `Std`, `Lean` and their submodules. -/
public def isCompilerModule (mod : Name) : Bool :=
  let root := mod.getRoot
  root == `Init || root == `Std || root == `Lean

/-- The extensions of the files of a module that an import loads (`Lean.ImportArtifacts`). -/
def importedExtensions : Array String := #[".olean", ".olean.server", ".olean.private", ".ir.sig", ".ir"]

/--
The trace of the toolchain's modules outside the compiler: the exact SHA-256 that the toolchain's manifest lists for
each file under `lib/lean/` that an import loads and that is not in the compiler's identity, in the manifest's order.
A toolchain without `compilerDigest` has the githash as its stamp, which covers every module: then nil. A toolchain
whose manifest cannot be read or names another digest: its githash, which every commit moves.
-/
public def toolchainModulesTrace (lean : LeanInstall) : BaseIO BuildTrace := do
  if lean.compilerDigest.isEmpty then return .nil "toolchain modules"
  let fallback := BuildTrace.ofHash (pureHash lean.githash) s!"toolchain modules, commit {lean.githash}"
  match ← (Lean.Toolchain.readManifest lean.sysroot).toBaseIO with
  | .ok (.ok m) =>
    unless m.digest == lean.compilerDigest do return fallback
    let mut h := Hash.nil
    for p in m.paths do
      if p.startsWith "lib/lean/" && importedExtensions.any (p.endsWith ·) && (m.normalized? p).isNone then
        h := h.mix (Hash.ofString s!"{p}\t{(m.exact? p).getD ""}")
    return .ofHash h "toolchain modules outside the compiler"
  | _ => return fallback

/--
`info` with `t`, the trace of the toolchain's modules outside the compiler, in the trace of every level its imports are
loaded at, the transitive ones included, so that every importer of the module takes it too.
-/
public def ModuleImportInfo.mixToolchainModules (info : ModuleImportInfo) (t : BuildTrace) : ModuleImportInfo :=
  { info with
    trace := info.trace.mix t
    transTrace := info.transTrace.mix t |>.withoutInputs
    metaTransTrace := info.metaTransTrace.mix t |>.withoutInputs
    allTransTrace := info.allTransTrace.mix t |>.withoutInputs
    legacyTransTrace := info.legacyTransTrace.mix t |>.withoutInputs
    irSigTrace := info.irSigTrace.mix t
    irSigTransTrace := info.irSigTransTrace.mix t |>.withoutInputs
    serverTrace := info.serverTrace.mix t
    serverTransTrace := info.serverTransTrace.mix t |>.withoutInputs
    serverAllTransTrace := info.serverAllTransTrace.mix t |>.withoutInputs
    irTransTrace := info.irTransTrace.mix t |>.withoutInputs
    irSigAllTransTrace := info.irSigAllTransTrace.mix t |>.withoutInputs }

/--
The import information `s` with the import `imp` of a module no package provides, which the compile finds in the
toolchain: unchanged for a module of the compiler, which the stamp covers, else with the trace of the toolchain's
modules outside the compiler (`ModuleImportInfo.mixToolchainModules`).
-/
public def addToolchainImport (s : Job ModuleImportInfo) (imp : Import) : FetchM (Job ModuleImportInfo) := do
  if isCompilerModule imp.module then return s
  let t := (← getBuildContext).toolchainModulesTrace
  return s.map (sync := true) (·.mixToolchainModules t)

end Lake
