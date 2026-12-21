import Lean
import Lean.Compiler.IR.EmitLLVM
import Lake

/-!
Census of the reads an import itself makes (LINUX-2221; review-usage-imports-r2.md R2-2). A read through the native hook
`noteUsageImportBookkeepingNative` reaches the `.usage` field `importBookkeeping`, and `lake usage-imports` does not
count it as a read of the compile's own code. So only the import's own bookkeeping may reach it: the header's deprecation
check and the C and LLVM emitters' per-import initializer names. The hook is private, and its readers take an
`ImportBookkeepingToken`, whose constructor and one value are private too. This census lists every declaration, in every
module that `Lean`, `Lean.Compiler.IR.EmitLLVM` and `Lake` reach (this file is not a `module`, so it imports them all at
the private level and sees every private value), whose value names the hook or the token: the lists must be exactly the
ones below. The control is a planted holder, `plantedBookkeepingCaller`, a definition this census adds whose value is the
token: the census reports it, and nothing else outside the lists.
-/

open Lean

/-- The declarations that must be private (by their names without the private prefix). -/
def mustBePrivate : List Name :=
  [`Lean.noteUsageImportBookkeepingNative, `Lean.ImportBookkeepingToken.mk, `Lean.importBookkeepingToken]

/-- The hook and the token, and the declarations allowed to name each. -/
def expected : List (Name × List Name) := [
  (`Lean.noteUsageImportBookkeepingNative, [`Lean.PersistentEnvExtension.getModuleEntriesForImport]),
  (`Lean.importBookkeepingToken, [`Lean.Elab.checkDeprecatedImports, `Lean.Compiler.LCNF.emitInitFn,
    `Lean.Compiler.LCNF.emitLegacyInitFn, `Lean.IR.EmitLLVM.emitInitFn])]

#eval show CoreM Unit from do
  let targets : NameSet := mustBePrivate.foldl (fun s n => s.insert n) {}
  let found : NameMap Name := (← getEnv).constants.fold (init := {}) fun m n _ =>
    let u := privateToUserName n
    if targets.contains u then m.insert u n else m
  for t in mustBePrivate do
    let some n := found.get? t | throwError "no declaration {t}"
    unless isPrivateName n do throwError "{t} is not private"
  -- The control: a definition whose value is the token
  let some token := found.get? `Lean.importBookkeepingToken | throwError "no token"
  let some ci := (← getEnv).find? token | throwError "no declaration {token}"
  addDecl <| .defnDecl {
    name := `plantedBookkeepingCaller, levelParams := [], type := ci.type
    value := mkConst token, hints := .opaque, safety := .safe }
  -- Who names the hook and the token, by name without the private prefix
  let callers : NameMap NameSet := (← getEnv).constants.fold (init := {}) fun m n ci => Id.run do
    let some v := ci.value? (allowOpaque := true) | return m
    let mut m := m
    for c in v.getUsedConstants do
      let u := privateToUserName c
      if expected.any (·.1 == u) && found.get? u == some c then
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
  IO.println s!"private: {mustBePrivate.length}"
  IO.println s!"planted holder plantedBookkeepingCaller reported: {planted}"
  IO.println s!"other holders: {unexplained.toList}"
