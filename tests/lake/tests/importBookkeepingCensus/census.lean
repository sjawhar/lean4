import Lean
import Lean.Compiler.IR.EmitLLVM
import Lake

/-!
Census of the reads an import itself makes (LINUX-2221; review-usage-imports-r2.md R2-2). A read through the hook
`noteUsageImportBookkeeping` reaches the `.usage` field `importBookkeeping`, and `lake usage-imports` does not count it
as a read of the compile's own code. So only the import's own bookkeeping may reach that hook: the header's deprecation
check and the C and LLVM emitters' per-import initializer names. The hook and its four readers are private, and this
census lists every declaration, in every module that `Lean`, `Lean.Compiler.IR.EmitLLVM` and `Lake` reach (this file is
not a `module`, so it imports them all at the private level and sees every private value), whose value names one of
them: the list must be exactly the callers below. The control is a planted caller, `plantedBookkeepingCaller`, a
definition this census adds whose value is the deprecation reader: the census reports it, and nothing else outside the
list.
-/

open Lean

/-- Each import-only declaration (by its name without the private prefix), and the declarations allowed to name it. -/
def expected : List (Name × List Name) := [
  (`Lean.noteUsageImportBookkeepingNative, [`Lean.noteUsageImportBookkeeping]),
  (`Lean.noteUsageImportBookkeeping, [`Lean.PersistentEnvExtension.getModuleEntriesForImport]),
  (`Lean.PersistentEnvExtension.getModuleEntriesForImport, [`Lean.ModuleEnvExtension.getStateByIdxForImport?]),
  (`Lean.ModuleEnvExtension.getStateByIdxForImport?,
    [`Lean.Environment.getDeprecatedModuleByIdxForImport?, `Lean.Environment.getModulePackageByIdxForImport?]),
  (`Lean.Environment.getModulePackageByIdxForImport?,
    [`Lean.Compiler.LCNF.emitInitFn, `Lean.Compiler.LCNF.emitLegacyInitFn, `Lean.IR.EmitLLVM.emitInitFn]),
  (`Lean.Environment.getDeprecatedModuleByIdxForImport?, [`Lean.Elab.checkDeprecatedImports])]

#eval show CoreM Unit from do
  let targets : NameSet := expected.foldl (fun s (n, _) => s.insert n) {}
  -- Every import-only declaration exists, and is private
  let found : NameMap Name := (← getEnv).constants.fold (init := {}) fun m n _ =>
    let u := privateToUserName n
    if targets.contains u then m.insert u n else m
  for (t, _) in expected do
    let some n := found.get? t | throwError "no declaration {t}"
    unless isPrivateName n do throwError "{t} is not private"
  -- The control: a definition whose value is the deprecation reader
  let some reader := found.get? `Lean.Environment.getDeprecatedModuleByIdxForImport? | throwError "no reader"
  let some ci := (← getEnv).find? reader | throwError "no declaration {reader}"
  addDecl <| .defnDecl {
    name := `plantedBookkeepingCaller, levelParams := [], type := ci.type
    value := mkConst reader, hints := .opaque, safety := .safe }
  -- Who names each of them, by name without the private prefix
  let callers : NameMap NameSet := (← getEnv).constants.fold (init := {}) fun m n ci => Id.run do
    let some v := ci.value? (allowOpaque := true) | return m
    let mut m := m
    for c in v.getUsedConstants do
      let u := privateToUserName c
      if targets.contains u && found.get? u == some c then
        m := m.insert u ((m.getD u {}).insert (privateToUserName n))
    return m
  let mut others : Array (Name × Name) := #[]
  for (t, allowed) in expected do
    let got := (callers.getD t {}).toList
    for g in got do
      unless allowed.contains g do others := others.push (t, g)
    for a in allowed do
      unless got.contains a do throwError "{a} no longer names {t}: update the census and INTERFACE.md"
  let planted := others.any (·.2 == `plantedBookkeepingCaller)
  let unexplained := others.filter (·.2 != `plantedBookkeepingCaller)
  IO.println s!"import-only declarations, all private: {expected.length}"
  IO.println s!"planted caller plantedBookkeepingCaller reported: {planted}"
  IO.println s!"other callers: {unexplained.toList}"
