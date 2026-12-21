/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Compiler.ModPkgExt
public import Lean.ImportBookkeepingToken
import all Lean.Environment  -- for the raw reader of a module's entries
import all Lean.Compiler.ModPkgExt  -- for the package table

/-!
The reads that an import itself makes, apart from the compile's own code: the C and LLVM emitters' per-import initializer
names here, the header's deprecation check in `Lean.Elab.ImportBookkeeping`. Each reader takes an
`ImportBookkeepingToken`, which only code that `import all`s `Lean.ImportBookkeepingToken` holds, and records its read
through the native hook `lean_usage_note_module_bookkeeping`: the usage writer counts it among the module's reads, so no
cutoff decision depends on it, and lists it apart as `importBookkeeping` when nothing else read the same pair, which
`lake usage-imports` does not count as a need.

This module must store no specialization entry: a legacy importer reads every module's entries, and a new provider of a
specialization can change which one its compile uses (`Lean.Compiler.LCNF.Specialize`, the specialization cache).
-/

namespace Lean

universe u

@[never_extract, extern "lean_usage_note_module_bookkeeping"]
def noteUsageImportBookkeepingNative {α : Type u} (ext mod : @& Name) (x : α) : α := x

/-- `PersistentEnvExtension.getModuleEntries` for a read that the import of module `m` itself makes, recorded as
import bookkeeping, not as a read of the compile's own code. -/
@[noinline, nospecialize]
public def PersistentEnvExtension.getModuleEntriesForImport {α β σ : Type} [Inhabited σ] (_ : ImportBookkeepingToken)
    (ext : PersistentEnvExtension α β σ) (env : Environment) (m : ModuleIdx) : Array α :=
  let env := if usageReadsEnabled () then
    noteUsageImportBookkeepingNative ext.name env.header.moduleNames[m]! env else env
  ext.getModuleEntriesRaw env m

/-- `ModuleEnvExtension.getStateByIdx?` for a read that the import of module `idx` itself makes. -/
@[nospecialize]
public def ModuleEnvExtension.getStateByIdxForImport? {σ : Type} [Inhabited σ] (tok : ImportBookkeepingToken)
    (ext : ModuleEnvExtension σ) (env : Environment) (idx : ModuleIdx) : Option σ :=
  (PersistentEnvExtension.getModuleEntriesForImport tok ext env idx)[0]?

/-- `Environment.getModulePackageByIdx?` for the C and LLVM emitters' per-import initializer names, a read that the import
itself makes. -/
public def Environment.getModulePackageByIdxForImport? (tok : ImportBookkeepingToken) (env : Environment)
    (idx : ModuleIdx) : Option PkgId :=
  (ModuleEnvExtension.getStateByIdxForImport? tok modPkgExt env idx).join

end Lean
