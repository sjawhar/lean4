/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.CoreM
public import Lean.EnvExtension
import Lean.PrivateName
import Init.While
import Lean.Util.FoldConsts

public section

/-!
Strict mode's options and its judgement of an `initialize` (`usage.strict`; the check is `Lean.ModuleUsage.Strict`).
An `initialize` whose value holds a mutable cell (`ioRef`) or registers a non-persistent environment extension
(`envExtension`) is reported to the command that declares it. In a strict compile, an `initialize` whose value is a
persistent extension that only its own module's code reads (a raw extension type, `rawExtensionTypes`) is tagged, so
that a strict importer's whole read of that extension is judged as the strict module's own read (`whole`); a whole read
of an extension that Lean's or a library's code reads (a simp set, simprocs, Batteries' or Iris' extensions) is not.
-/

namespace Lean.ModuleUsage.Strict

register_builtin_option usage.strict : Bool := {
  defValue := false
  descr := "strict mode: a command that reads a value no question of the compile's trace binds (an environment \
    variable, a clock, the heartbeat counter, randomness, a file, a program), includes a file outside the package, \
    declares an initialize holding a mutable cell or a non-persistent extension, or reads every imported constant, \
    the module list or the whole state of an extension a strict module registers is an error, one per command and \
    kind (`usage.strictAllow`). Taken only from the compile's options (-Dusage.strict=true, or Lake's leanOptions)"
}

register_builtin_option usage.strictAllow : String := {
  defValue := ""
  descr := "the strict-mode kinds (`usage.strict`) a command may read, comma-separated: getenv, clock, heartbeats, \
    random, file, process, includeStr, ioRef, envExtension, allConsts, modules, whole"
}

/-- Every kind strict mode judges, in the order a command's errors are reported. -/
def kinds : Array String := #["getenv", "clock", "heartbeats", "random", "file", "process", "includeStr", "ioRef",
  "envExtension", "allConsts", "modules", "whole"]

/-- The `initialize` declarations of strict modules whose value is a raw persistent extension (`rawExtensionTypes`),
tagged at every level of the declaring module's data, so that an importer's check reads a tag through a keyed
question (`TagDeclarationExtension.isTagged` records the declaration's `entry`). -/
builtin_initialize strictExtensionsExt : TagDeclarationExtension ← mkTagDeclarationExtensionExportingPrivate

/-- The types whose values are mutable cells: a reference, a promise, a cancellation token, a lock or channel of
`Std.Sync`. -/
private def cellTypes : Array Name := #[`ST.Ref, `IO.Ref, `IO.Promise, `IO.CancelToken, `Std.Mutex, `Std.BaseMutex,
  `Std.RecursiveMutex, `Std.BaseRecursiveMutex, `Std.SharedMutex, `Std.BaseSharedMutex, `Std.Condvar, `Std.Channel,
  `Std.CloseableChannel, `Std.Semaphore, `Std.Barrier, `Std.Notify, `Std.Broadcast, `Std.CancellationToken,
  `Std.CancellationContext]

/-- The persistent extension types whose state only the registering module's code reads whole: the raw registrations
and the attribute wrappers. Simp sets, simprocs and labels, which Lean's own code reads, are not among them. -/
private def rawExtensionTypes : Array Name := #[`Lean.PersistentEnvExtension, `Lean.SimplePersistentEnvExtension,
  `Lean.ScopedEnvExtension, `Lean.SimpleScopedEnvExtension, `Lean.TagDeclarationExtension,
  `Lean.MapDeclarationExtension, `Lean.TagAttribute, `Lean.ParametricAttribute, `Lean.EnumAttributes,
  `Lean.KeyedDeclsAttribute]

/-- Whether constant `c` is the toolchain's (declared in a module of `Init`, `Std`, `Lean` or `Lake`), whose types
strict mode does not look into. -/
private def isToolchainConst (env : Environment) (c : Name) : Bool :=
  (env.getModuleIdxFor? c).any fun i => [`Init, `Std, `Lean, `Lake].contains i.module.getRoot

/-- The forbidden kinds an `initialize`'s value of type `type` holds: `ioRef` for a mutable cell (`cellTypes`),
`envExtension` for a non-persistent environment extension, also through the definitions and structures declared
outside the toolchain that `type` names, which can wrap either. -/
private def forbiddenIn (env : Environment) (type : Expr) : Array String := Id.run do
  let mut todo := type.getUsedConstants
  let mut seen : NameSet := {}
  let mut found : Array String := #[]
  while !todo.isEmpty do
    let c := todo.back!
    todo := todo.pop
    if seen.contains c then continue
    seen := seen.insert c
    if cellTypes.contains c then
      unless found.contains "ioRef" do found := found.push "ioRef"
    else if c == `Lean.EnvExtension then
      unless found.contains "envExtension" do found := found.push "envExtension"
    else if !isToolchainConst env c then
      match env.find? c with
      | some (.defnInfo v) => todo := todo ++ v.value.getUsedConstants
      | some (.inductInfo v) =>
        for ctor in v.ctors do
          if let some ci := env.find? ctor then todo := todo ++ ci.type.getUsedConstants
      | _ => pure ()
  return found

/-- Whether `type`'s head, through definitions declared outside the toolchain, is a raw extension type
(`rawExtensionTypes`). -/
private def isRawExtension (env : Environment) : (fuel : Nat) → Expr → Bool
  | 0, _ => false
  | fuel + 1, type =>
    match type.getAppFn with
    | .const c us =>
      if rawExtensionTypes.contains c then true
      else if isToolchainConst env c then false
      else match env.find? c with
        | some (.defnInfo v) => isRawExtension env fuel ((v.value.instantiateLevelParams v.levelParams us).beta type.getAppArgs)
        | _ => false
    | _ => false

/--
Judges the `initialize` that declares `declName` of type `type` (an `[init]` or `[builtin_init]` declaration with an
initialization function): reports each forbidden kind its value holds (`forbiddenIn`) to the command that runs
(`IO.observeBoundary`), and in a strict compile tags it when its value is a raw extension (`strictExtensionsExt`).
-/
def noteInit (declName : Name) (type : Expr) : CoreM Unit := do
  let env ← getEnv
  let name := (privateToUserName? declName).getD declName
  for k in forbiddenIn env type do
    IO.observeBoundary k name.toString
  if usage.strict.get (← getOptions) && isRawExtension env 16 type then
    modifyEnv (strictExtensionsExt.tag · declName)

end Lean.ModuleUsage.Strict
