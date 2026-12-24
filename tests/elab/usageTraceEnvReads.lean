import Lean
open Lean

/-!
The questions that reads of the environment's module data and of the githash ask (C1 rows 19 to 23, LINUX-2693), from
the recorder's snapshot (`Lean.Util.UsedByChecks`). Each check reads modules that no other check reads, and a check that
requires the absence of a question that the recorder keeps as one flag per process (`modules`, `toolchainInfo`) runs
before the check that asks it. Every read is an argument of an IO step that is not inlined (`now`), so that the compiler
cannot move it past the snapshot that follows it.
-/

/-- The questions recorded so far. -/
structure Asked where
  members : Array Name
  moduleList : Bool
  idxs : Array Name
  orders : Array (Name × Name)
  toolchainInfo : Bool

def asked : IO Asked := do
  return {
    members := ← usageReadModuleMembers
    moduleList := ← usageModuleListRead
    idxs := ← usageReadModuleIdxs
    orders := ← usageReadModuleOrders
    toolchainInfo := ← usageToolchainInfoRead }

/-- Whether the process read the githash before the recorder installed its hook, as a closed constant computed at
startup does (`src/runtime/platform.cpp`). -/
@[extern "lean_githash_read_unhooked"]
opaque githashReadUnhooked : Unit → Bool

/-- `x`, as an IO step that the compiler cannot inline: `x` is computed before it. -/
@[noinline] def now (x : α) : IO α := pure x

def asksOrder (o : Asked) (a b : Name) : Bool :=
  o.orders.any fun (x, y) => x == a && y == b || x == b && y == a

#eval show IO Unit from do
  enableUsageRecording
  enableUsageReads

/-! A handle's position read as a number asks `module` and `moduleIdx`; a membership test alone asks no `moduleIdx`. -/

/-- info: module: true, moduleIdx: true -/
#guard_msgs in
#eval show CoreM Unit from do
  let env ← getEnv
  let n? ← now ((env.getModuleIdx? `Lean.Data.Trie).map (·.toNat))
  let a ← asked
  logInfo m!"module: {a.members.contains `Lean.Data.Trie}, moduleIdx: {n?.isSome && a.idxs.contains `Lean.Data.Trie}"

/-- info: module: true, moduleIdx: false -/
#guard_msgs in
#eval show CoreM Unit from do
  let env ← getEnv
  let found ← now <| (env.getModuleIdx? `Lean.Data.RBMap).isSome
  let a ← asked
  logInfo m!"module: {found && a.members.contains `Lean.Data.RBMap}, moduleIdx: {a.idxs.contains `Lean.Data.RBMap}"

/-- info: module: true, moduleIdx: false -/
#guard_msgs in
#eval show CoreM Unit from do
  let env ← getEnv
  let absent ← now <| (env.getModuleIdx? `UsageTraceEnvReads.NoSuchModule).isNone
  let a ← asked
  logInfo m!"module: {absent && a.members.contains `UsageTraceEnvReads.NoSuchModule}, \
    moduleIdx: {a.idxs.contains `UsageTraceEnvReads.NoSuchModule}"

/-! Comparing two handles asks `moduleOrder` and no `moduleIdx`; equality and use as map keys ask nothing. -/

/-- info: compare: true, lt: true, moduleIdx: false -/
#guard_msgs in
#eval show CoreM Unit from do
  let env ← getEnv
  let some a := env.getModuleIdx? `Lean.Data.Position | throwError "not imported"
  let some b := env.getModuleIdx? `Lean.Data.Json.Basic | throwError "not imported"
  let some c := env.getModuleIdx? `Lean.Data.Format | throwError "not imported"
  let some d := env.getModuleIdx? `Lean.Data.SMap | throwError "not imported"
  let ord ← now <| compare a b
  let afterCompare ← asked
  let _ ← now <| decide (c < d)
  let afterLt ← asked
  let compareAsked := ord != .eq && asksOrder afterCompare `Lean.Data.Position `Lean.Data.Json.Basic &&
    !asksOrder afterCompare `Lean.Data.Format `Lean.Data.SMap
  let ltAsked := asksOrder afterLt `Lean.Data.Format `Lean.Data.SMap
  let idxAsked := [`Lean.Data.Position, `Lean.Data.Json.Basic, `Lean.Data.Format, `Lean.Data.SMap].any
    afterLt.idxs.contains
  logInfo m!"compare: {compareAsked}, lt: {ltAsked}, moduleIdx: {idxAsked}"

/-- info: nothing asked: true -/
#guard_msgs in
#eval show CoreM Unit from do
  let env ← getEnv
  let some a := env.getModuleIdx? `Lean.Data.Lsp.Basic | throwError "not imported"
  let some b := env.getModuleIdx? `Init.Data.Array.QSort | throwError "not imported"
  let some c := env.getModuleIdx? `Lean.Data.PersistentHashMap | throwError "not imported"
  let before ← asked
  let (names, same) ← now <|
    let m : Std.HashMap ModuleIdx Nat := ({} : Std.HashMap ModuleIdx Nat).insert a 1 |>.insert b 2 |>.insert c 3
    (m.fold (init := #[]) fun acc i _ => acc.push i.module, a == a && !(a == b) && m.contains c)
  let after ← asked
  let nothing := same && names.size == 3 && after.idxs.size == before.idxs.size &&
    after.orders.size == before.orders.size && !after.moduleList
  logInfo m!"nothing asked: {nothing}"

/-! A read that reveals the module list asks `modules`. -/

/-- info: modules before: false, modules after: true -/
#guard_msgs in
#eval show CoreM Unit from do
  let env ← getEnv
  let before := (← asked).moduleList
  let n ← now <| env.header.moduleNames.size
  let after := (← asked).moduleList
  logInfo m!"modules before: {before}, modules after: {n > 0 && after}"

/-! No read of the githash so far, at startup or since, asks nothing; a read of `Lean.githash` asks `toolchainInfo`. -/

/-- info: read before the hook: false, toolchainInfo: false -/
#guard_msgs in
#eval show CoreM Unit from do
  logInfo m!"read before the hook: {githashReadUnhooked ()}, toolchainInfo: {(← asked).toolchainInfo}"

/-- info: toolchainInfo: true -/
#guard_msgs in
#eval show CoreM Unit from do
  let h ← now <| Lean.githash
  logInfo m!"toolchainInfo: {!h.isEmpty && (← asked).toolchainInfo}"
