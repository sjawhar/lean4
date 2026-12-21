/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Util.RemoteRecord
public import Lake.Util.Log
public import Lake.Util.Reclient
import Init.Data.String.Search
import Init.Data.String.TakeDrop
import Init.Data.String.Legacy
import Std.Sync.Mutex

open System Lean

namespace Lake.RemoteExec

public inductive ErrorCode
  | unavailable | notFound | oom | timeout | diskLimit | invalid | unauthenticated | permissionDenied | internal
  deriving DecidableEq, Repr, Inhabited

public def ErrorCode.toString : ErrorCode → String
  | .unavailable => "UNAVAILABLE" | .notFound => "NOT_FOUND" | .oom => "OOM" | .timeout => "TIMEOUT"
  | .diskLimit => "DISK_LIMIT" | .invalid => "INVALID" | .unauthenticated => "UNAUTHENTICATED"
  | .permissionDenied => "PERMISSION_DENIED" | .internal => "INTERNAL"

/-- Whether an answer with this code says that the service ran the action and it failed there (contract C5.1): it is
the result of the action's target, counted as executed, and no reason to fall back. -/
public def ErrorCode.ranAndFailed (c : ErrorCode) : Bool :=
  c == .oom || c == .timeout || c == .diskLimit

public structure Error where
  code : ErrorCode
  codeText : String := code.toString
  message : String
  missing : Array Digest := #[]
  action? : Option String := none
  stdoutDigest? : Option Digest := none
  stderrDigest? : Option Digest := none
  terminationSignal? : Option String := none
  limits? : Option JsonObject := none
  deriving Inhabited

public instance : ToString Error := ⟨(·.message)⟩

public structure ClientConfig where
  reclient : ReclientConfig
  lean : FilePath
  platform : String
  leanGithash : String
  invocationId : String
  skipCache : Bool

public structure OutputFile where
  rel : String
  digest : Digest
  executable : Bool := false
  deriving Inhabited, Repr

public structure RunResult where
  action : String := ""
  cached : Bool := false
  exitCode : Int := 0
  terminationSignal? : Option String := none
  stdout : String := ""
  stderr : String := ""
  stdoutDigest? : Option Digest := none
  stderrDigest? : Option Digest := none
  limits? : Option JsonObject := none
  outputs : Array OutputFile := #[]
  deriving Inhabited

public structure MaterializeResult where
  written : Nat := 0
  present : Nat := 0
  bytes : Nat := 0
  deriving Inhabited

public def MaterializeResult.ofJson? (j : Json) : Except String MaterializeResult := do
  let o ← JsonObject.fromJson? j
  return {
    written := ← o.getD "written" 0
    present := ← o.getD "present" 0
    bytes := ← o.getD "bytes" 0
  }

private builtin_initialize proxyRef : Std.Mutex (Option Reclient) ← Std.Mutex.new none

private def start (cfg : ClientConfig) : IO Reclient :=
  proxyRef.atomically do
    if let some proxy ← get then return proxy
    let proxy ← Reclient.start cfg.reclient
    set (some proxy)
    return proxy

public def shutdown : BaseIO Unit := do
  let some proxy ← proxyRef.atomically (modifyGet fun p => (p, none)) | return
  if let .error err ← proxy.stop.toBaseIO then
    (IO.eprintln s!"lake: {err}").catchExceptions fun _ => pure ()

private def errorCode (message : String) : ErrorCode :=
  if message.contains "Unauthenticated" then .unauthenticated
  else if message.contains "PermissionDenied" then .permissionDenied
  else if message.contains "DeadlineExceeded" then .timeout
  else if message.contains "NotFound" then .notFound
  else if message.contains "Unavailable" then .unavailable
  else if message.contains "InvalidArgument" || message.contains "FailedPrecondition" then .invalid
  else .internal

private structure WorkerDetails where
  terminationSignal? : Option String := none
  limits? : Option JsonObject := none
  failure? : Option (ErrorCode × String) := none

/-- Translate the worker fields retained by stock reproxy. Absent limits are not zero limits. -/
private def readWorkerDetails (log : ReclientLog) : Except String WorkerDetails := do
  let terminationSignal? := log.auxiliary.get? "terminationSignal"
  let kills? := log.auxiliary.get? "oomKills"
  let written? := log.auxiliary.get? "writtenBytes"
  let diskLimit? := log.auxiliary.get? "diskLimitExceeded"
  if kills?.isNone && written?.isNone && diskLimit?.isNone then return {terminationSignal?}
  let field (name : String) (value : Option String) : Except String Nat :=
    match value with
    | none => .ok 0
    | some value => match value.toNat? with
      | some n => .ok n
      | none => .error s!"invalid worker field {name}: {value}"
  let oomKills ← field "oomKills" kills?
  let writtenBytes ← field "writtenBytes" written?
  let diskLimitExceeded ← match diskLimit? with
    | none | some "false" => pure false
    | some "true" => pure true
    | some value => throw s!"invalid worker field diskLimitExceeded: {value}"
  let limits := JsonObject.empty |>.insert "oomKills" oomKills
    |>.insert "writtenBytes" writtenBytes |>.insert "diskLimitExceeded" diskLimitExceeded
  let failure? := if oomKills > 0 then
      some (ErrorCode.oom, "the worker ran out of memory")
    else if diskLimitExceeded then
      some (.diskLimit, "the action exceeded the worker's disk limit")
    else none
  return {terminationSignal?, limits? := some limits, failure?}

private def run (proxy : Reclient) (action : ReclientAction) : IO (Except Error RunResult) := do
  let r ← proxy.run action
  let log ← match r.actionLog with
    | .ok j => pure j
    | .error msg => return .error {code := .invalid, message := s!"{r.output.stderr}\n{msg}"}
  let worker ← match readWorkerDetails log with
    | .ok worker => pure worker
    | .error message => return .error {code := .internal, message}
  let failure? := if log.status == "TIMEOUT" then
      some (ErrorCode.timeout, if log.message.isEmpty then "the remote action timed out" else log.message)
    else if let some workerFailure := worker.failure? then some workerFailure
    else if log.status == "SUCCESS" || log.status == "CACHE_HIT" || log.status == "NON_ZERO_EXIT" then none
    else
      let message := if log.message.isEmpty then r.output.stderr else log.message
      some (if r.missing.isEmpty then errorCode message else .unavailable, message)
  if let some (code, message) := failure? then
    return .error {
      code, message, missing := r.missing
      action? := if log.action.isEmpty then none else some log.action
      stdoutDigest? := log.stdoutDigest?
      stderrDigest? := log.stderrDigest?
      terminationSignal? := worker.terminationSignal?
      limits? := worker.limits?
    }
  unless (log.status == "NON_ZERO_EXIT") == (r.output.exitCode != 0) &&
      (log.exitCode != 0) == (r.output.exitCode != 0) do
    return .error {code := .internal, message := "rewrapper exit code and action log disagree"}
  return .ok {
    action := log.action
    cached := log.cached
    exitCode := log.exitCode
    terminationSignal? := worker.terminationSignal?
    stdout := r.output.stdout
    stderr := r.output.stderr
    stdoutDigest? := log.stdoutDigest?
    stderrDigest? := log.stderrDigest?
    limits? := worker.limits?
    outputs := log.outputs.map fun o => {rel := o.rel, digest := o.digest, executable := o.executable}
  }

private def clientIO (action : IO (Except Error α)) : BaseIO (Except Error α) := do
  match ← action.toBaseIO with
  | .ok x => return x
  | .error e => return .error {code := .invalid, message := toString e}

/-- Verify the compiler on the selected worker before trusting its module outputs. -/
public def probe (cfg : ClientConfig) : BaseIO (Except Error Json) :=
  clientIO do
    let proxy ← start cfg
    let result ← run proxy {
      argv := #[cfg.lean.toString, "--githash"]
      env := #[]
      platform := cfg.platform
      timeoutSecs := 15
      inputs := #[], inputDirs := #[], outputs := #[]
      invocationId := cfg.invocationId
      target := "verify Lean toolchain"
      skipCache := true
    }
    match result with
    | .error e => return .error e
    | .ok r =>
      let hash := r.stdout.trimAscii.copy
      let verified := r.exitCode == 0 && !cfg.leanGithash.isEmpty && hash == cfg.leanGithash
      return .ok <| Json.mkObj [
        ("reachable", toJson true), ("toolchainGithash", toJson hash), ("toolchainVerified", toJson verified)]

private def readPairs (o : JsonObject) (name : String) : Except String (Array (String × String)) := do
  let pairs ← o.getAs JsonObject name
  pairs.toArray.mapM fun (k, v) => do return (k, ← v.getStr?)

private def makeAction (cfg : ClientConfig) (data : Json) : Except String ReclientAction := do
  let o ← JsonObject.fromJson? data
  let inputs ← (← o.getAs (Array JsonObject) "inputs").mapM fun i => do
    let rel ← i.get "rel"
    let body ← if let some d ← i.get? "digest" then
      pure (.digest d)
    else
      pure (.file (FilePath.mk (← i.get "path")) (← i.get? "executable"))
    return {rel, body}
  let files ← (← o.getAs (Array JsonObject) "files").mapM fun i => do
    let content ← i.getAs String "contents"
    return {rel := ← i.get "rel", body := .text content.toUTF8 (← i.getD "executable" false)}
  let platform ← readPairs o "platform"
  let inputDirs ← o.getAs (Array String) "inputDirs"
  return {
    argv := ← o.get "argv"
    env := ← readPairs o "env"
    platform := String.intercalate "," (platform.toList.map fun (k, v) => s!"{k}={v}")
    timeoutSecs := ← o.get "timeoutSecs"
    inputs := inputs ++ files
    inputDirs
    outputs := ← o.get "outputs"
    skipCache := cfg.skipCache || (← o.getD "skipCacheLookup" false)
    invocationId := cfg.invocationId
    target := ← o.get "target"
  }

public def execute (cfg : ClientConfig) (params : Json) : BaseIO (Except Error RunResult) :=
  clientIO do
    let request : Except String (ReclientAction × Array String) := do
      let fields ← JsonObject.fromJson? params
      return (← makeAction cfg params, ← fields.getD "discardOutputs" #[])
    match request with
    | .error e => return .error {code := .invalid, message := s!"invalid reclient action: {e}"}
    | .ok (action, discardOutputs) =>
      let proxy ← start cfg
      let result ← run proxy action
      return result.map fun r => {r with outputs := r.outputs.filter (!discardOutputs.contains ·.rel)}

public def materialize (cfg : ClientConfig) (files : Array (Digest × FilePath × Bool)) :
    BaseIO (Except Error MaterializeResult) :=
  clientIO do
    let proxy ← start cfg
    let mut written := 0
    let mut bytes := 0
    for (digest, file, executable) in files do
      match ← proxy.download digest file executable with
      | .ok _ =>
        written := written + 1
        bytes := bytes + digest.size
      | .error message =>
        let code := errorCode message
        let missing := if code == .notFound then #[digest] else #[]
        return .error {code, message, missing}
    return .ok {written, bytes}

end Lake.RemoteExec
