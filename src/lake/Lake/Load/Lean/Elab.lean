/-
Copyright (c) 2021 Mac Malone. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Mac Malone
-/
module

prelude
public import Lake.Load.Config
import Lean.Compiler.IR.CompilerM
import Lean.Elab.Frontend
import Lake.DSL.Extensions
import Lake.Util.IO
import Lake.Util.JsonObject
import Init.System.Platform
import Lake.DSL.AttributesCore

/-! # Lean Configuration Elaborator

This module contains the definitions to elaborate a Lake configuration file.
-/


open System Lean

namespace Lake

/- Cache for the imported header environment of Lake configuration files. -/
builtin_initialize importEnvCache :
  IO.Ref (Std.HashMap (Array Import) Environment) ← IO.mkRef {}

/-- Like `importModules`, but fetch the resulting import state from the cache if possible. -/
public def importModulesUsingCache
  (imports : Array Import) (opts : Options) (trustLevel : UInt32)
: IO Environment := do
  if let some env := (← importEnvCache.get)[imports]? then
    return env

  unsafe enableInitializersExecution  -- needed for `loadExts`
  let env ← importModules (loadExts := true) imports opts trustLevel
  importEnvCache.modify (·.insert imports env)
  return env

/-- Like `Lean.Elab.processHeader`, but using `importEnvCache`. -/
-- TODO: Update to incorporate the module system
def processHeader
  (header : TSyntax ``Parser.Module.header) (opts : Options)
  (inputCtx : Parser.InputContext) : StateT MessageLog IO Environment
:= do
  try
    let imports := Elab.headerToImports header
    importModulesUsingCache imports opts 1024
  catch e =>
    let pos := inputCtx.fileMap.toPosition <| header.raw.getPos?.getD 0
    modify (·.add { fileName := inputCtx.fileName, data := toString e, pos })
    mkEmptyEnvironment

/-- Main module `Name` of a Lake configuration file. -/
public def configModuleName : Name := `lakefile

/-- Elaborate `configFile` with the given package directory and options. -/
def elabConfigFile
  (pkgIdx : Nat) (pkgName : Name) (pkgDir : FilePath) (lakeOpts : NameMap String)
  (leanOpts := Options.empty) (configFile := pkgDir / defaultLeanConfigFile)
: LogIO Environment := do

  -- Read file and initialize environment
  let input ← IO.FS.readFile configFile
  let inputCtx := Parser.mkInputContext input configFile.toString
  let (header, parserState, messages) ← Parser.parseHeader inputCtx
  let (env, messages) ← StateT.run (processHeader header leanOpts inputCtx) messages
  let env := env.setMainModule configModuleName

  -- Configure extensions
  let env := nameExt.setState env ⟨pkgIdx, pkgName⟩
  let env := dirExt.setState env pkgDir
  let env := optsExt.setState env lakeOpts

  -- Elaborate File
  let commandState := Elab.Command.mkState env messages leanOpts
  let s ← Elab.IO.processCommands inputCtx parserState commandState

  -- Log messages
  s.commandState.messages.forM (logMessage ·)

  -- Check result
  if s.commandState.messages.hasErrors then
    error s!"{configFile}: package configuration has errors"
  else
    return s.commandState.env

set_option compiler.ignoreBorrowAnnotation true in
/--
`Lean.Kernel.Environment.add` is now private, this is an exported helper wrapping it for
`Lean.Environment`.
-/
@[extern "lake_environment_add"]
opaque addToEnv (env : Environment) (_ : ConstantInfo) : Environment

/--
Import a configuration `.olean` (e.g., `lakefile.olean`).
Auxiliary definition for `importConfigFile`.
-/
def importConfigFileCore (olean : FilePath) (leanOpts : Options) : IO Environment := do
  /-
  We could import the olean together with its imports using one
  `importModules` call, but that would mean we pay for a full
  `finalizeImports` each time, which is linear in the number of imported
  constants and extension entries (in fact, it is paid two more times: when
  marking the `Environment` object as multi-threaded, and when releasing
  it). As most lakefiles use the same set of imports, we instead construct
  an `Environment` for it only once, and then apply the lakefile contents
  on top of it like the elaborator would. Thus the non-shared part of the
  `Environment` is very small.
  -/
  let (mod, _) ← readModuleData olean
  let env ← importModulesUsingCache mod.imports leanOpts 1024
  -- Apply constants (does not go through the kernel, so order is irrelevant)
  let env := mod.constants.foldl addToEnv env
  /-
  Below, we pass module environment extension entries to
  `PersistentEnvExtension.addEntryFn` - but for an extension of
  non-erased type `PersistentEnvExtension α β σ`, the former are of type
  `α` while `addEntryFn` expects `β`s (the type-erased
  `persistentEnvExtensionsRef` ought to be `unsafe` to prevent this from
  simply compiling but it isn't right now). Fortunately, all extensions
  relevant for workspace loading, which we filter for here, have `α = β`;
  entries for any other extensions can safely be ignored.
  -/
  let extDescrs ← persistentEnvExtensionsRef.get
  let extNameIdx ← mkExtNameMap 0
  let env := mod.entries.foldl (init := env) fun env (extName, ents) =>
    if lakeExts.contains extName then
      match extNameIdx[extName]? with
      | some entryIdx =>
        -- Use `sync` to avoid `async` checks, which are not relevant here as there is only one
        -- environment branch.
        ents.foldl (extDescrs[entryIdx]!.addEntry (asyncMode := .sync)) env
      | none => env
    else
      env
  return env
where
  lakeExts :=
    NameSet.empty
    -- Lake Persistent Extensions
    |>.insert ``packageAttr
    |>.insert ``packageDepAttr
    |>.insert ``postUpdateAttr
    |>.insert ``scriptAttr
    |>.insert ``defaultScriptAttr
    |>.insert ``leanLibAttr
    |>.insert ``leanExeAttr
    |>.insert ``externLibAttr
    |>.insert ``targetAttr
    |>.insert ``defaultTargetAttr
    |>.insert ``testDriverAttr
    |>.insert ``lintDriverAttr
    |>.insert ``moduleFacetAttr
    |>.insert ``packageFacetAttr
    |>.insert ``libraryFacetAttr
    -- Docstring Extension (e.g., for scripts)
    |>.insert ``docStringExt
    -- IR Extension (for constant evaluation)
    |>.insert ``IR.declMapExt

structure ConfigTrace where
  idx : Nat
  name : Name
  platform : String
  leanHash : String
  configHash : Hash
  options : NameMap String
  deriving ToJson, FromJson

private structure ConfigFailure where
  attempt : String
  log : Log
  deriving ToJson, FromJson

/--
Import the `.olean` for the configuration file if `reconfigure` is not set and
an up-to-date one exists (i.e., one with matching configuration and on the same
toolchain). Otherwise, elaborate the configuration and save it to the `.olean`.
-/
public def importConfigFile (cfg : LoadConfig) : LogIO Environment := do
  let some configName := FilePath.mk <$> cfg.configFile.fileName
    | error "invalid configuration file name"
  let configDir := cfg.configDir
  IO.FS.createDirAll configDir
  let olean := configDir / configName.withExtension "olean"
  let traceFile := configDir / configName.withExtension "olean.trace"
  let attemptFile := configDir / configName.withExtension "olean.attempt"
  let readAttempt : BaseIO (Option String) := do
    return (← (IO.FS.readFile attemptFile).toBaseIO).toOption
  let previousAttempt ← if cfg.reconfigure then readAttempt else pure none
  let reuseSuccess : BaseIO Bool := do
    if !cfg.reconfigure then
      return true
    -- A forced reconfiguration can reuse a result that completed after this invocation started.
    let attempt ← readAttempt
    return attempt.isSome && attempt != previousAttempt
  let readTrace (h : IO.FS.Handle) : IO (Json × Option ConfigFailure) := do
    let json := (Json.parse (← h.readToEnd)).toOption.getD .null
    let failure := (JsonObject.fromJson? json >>= (·.get "failure")).toOption
    return (json, failure)
  let writeTrace (h : IO.FS.Handle) (json : Json) : IO Unit := do
    h.rewind
    h.putStrLn json.pretty
    h.flush
    h.truncate
  let reuse (json : Json) (failure : Option ConfigFailure) (configHash : Hash)
      (previousFailure : Option String) (reuseSuccess : Bool) : LogIO (Option Environment) := do
    let .ok (trace : ConfigTrace) := fromJson? json | return none
    unless trace.idx == cfg.pkgIdx && trace.name == cfg.pkgName && trace.configHash == configHash &&
        trace.platform == System.Platform.target && trace.leanHash == cfg.lakeEnv.leanGithash &&
        (!cfg.reconfigure || toJson trace.options == toJson cfg.lakeOpts) do
      return none
    if let some failure := failure then
      -- A new invocation may retry a previous error. Waiters use the result of the attempt they joined.
      if some failure.attempt != previousFailure then
        errorWithLog failure.log.replay
      return none
    if reuseSuccess && (← olean.pathExists) then
      some <$> importConfigFileCore olean cfg.leanOpts
    else
      return none
  let elabConfig (h : IO.FS.Handle) (configHash : Hash) (lakeOpts : NameMap String) : LogIO Environment := do
    -- Remove the old output before updating the trace so an interrupted compile cannot make it current.
    match ← (IO.FS.removeFile olean).toBaseIO with
    | .ok _ | .error (.noFileOrDirectory ..) => pure ()
    | .error e => error e.toString
    let trace : ConfigTrace := {
      platform := System.Platform.target
      leanHash := cfg.lakeEnv.leanGithash
      configHash
      idx := cfg.pkgIdx
      name := cfg.pkgName
      options := lakeOpts}
    let json := toJson trace
    writeTrace h json
    let pos ← getLogPos
    let attempt := s!"{← IO.Process.getPID}:{← IO.monoNanosNow}"
    try
      let env ← elabConfigFile cfg.pkgIdx cfg.pkgName cfg.pkgDir lakeOpts cfg.leanOpts cfg.configFile
      Lean.writeModule env olean
      writeBinFileReplacing attemptFile attempt.toUTF8
      return env
    catch e =>
      let log := (← getLog).takeFrom pos
      let failure : ConfigFailure := {attempt, log}
      discard <| (writeTrace h (json.setObjVal! "failure" (toJson failure))).toBaseIO
      throw e
  let h ← match ← (IO.FS.Handle.mk traceFile .read).toBaseIO with
    | .ok h => pure h
    | .error (.noFileOrDirectory ..) =>
      discard <| IO.FS.Handle.mk traceFile .append
      IO.FS.Handle.mk traceFile .read
    | .error e => error e.toString
  let waited := !(← h.tryLock (exclusive := false))
  if waited then
    h.lock (exclusive := false)
  let (env?, previousFailure) ← try
    let configHash ← computeTextFileHash cfg.configFile
    let (json, failure) ← readTrace h
    let previousFailure := failure.map (·.attempt)
    let env? ← reuse json failure configHash (if waited then none else previousFailure)
      (← reuseSuccess)
    pure (env?, previousFailure)
  finally
    h.unlock
  if let some env := env? then
    return env
  -- Release the reader before waiting for the writer, then re-read on the same trace inode.
  let h ← IO.FS.Handle.mk traceFile .readWrite
  h.lock
  try
    let configHash ← computeTextFileHash cfg.configFile
    let (json, failure) ← readTrace h
    if let some env ← reuse json failure configHash previousFailure (← reuseSuccess) then
      return env
    let lakeOpts := if cfg.reconfigure then cfg.lakeOpts else
      ((JsonObject.fromJson? json >>= (·.get "options")).toOption.getD cfg.lakeOpts)
    elabConfig h configHash lakeOpts
  finally
    h.unlock
