/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Util.ReclientLog
import Lake.Util.Proc
import Lake.Util.Sha256
import Lake.Util.IO
import Lean.Util.ModuleUsage.Basic
import Init.Data.String.TakeDrop
import Init.Data.String.Length
import Init.Data.String.Search
import Init.Data.String.Legacy
import Init.Data.Iterators.Consumers.Collect
import Std.Data.HashSet.Basic

open Lean System

namespace Lake.RemoteExec

public structure ReclientConfig where
  endpoint : String
  instanceName : String
  binDir : FilePath
  caCert? : Option FilePath := none
  credentialsHelper? : Option FilePath := none
  logDir? : Option FilePath := none

public structure Reclient where
  root : FilePath
  logDir : FilePath
  socket : String
  bootstrap : FilePath
  rewrapper : FilePath
  remotetool : FilePath
  wrapperDigest : String
  casFlags : Array String
  logLaunches : Bool
  nextFetch : IO.Ref Nat

private def runProgram (exe : FilePath) (args : Array String)
    (env : Array (String × Option String) := #[]) : IO IO.Process.Output :=
  outputProc {cmd := exe.toString, args, env}

public def Reclient.stop (r : Reclient) : IO Unit := do
  let out ← runProgram r.bootstrap #[
    s!"--server_address={r.socket}", s!"--output_dir={r.root}", s!"--log_dir={r.logDir}",
    "--service_no_auth", "--shutdown", "--shutdown_seconds=10"]
  if out.exitCode != 0 || (← (r.root / "r.pid").pathExists) then
    throw (IO.userError s!"stopping reproxy at {r.socket}: {out.stderr}")
  IO.FS.removeDirAll r.root

private def proxyTempDir : IO FilePath := do
  -- Reclient derives the scanner socket by substituting `reproxy` in the whole address.
  -- Keep both sockets short and independent of the staging directory in TMPDIR.
  let out ← outputProc {cmd := "mktemp", args := #["-d", "/tmp/lake-re.XXXXXXXXXX"]}
  if out.exitCode != 0 then throw (IO.userError s!"creating reproxy socket directory: {out.stderr}")
  return FilePath.mk out.stdout.trimAscii.copy

public def Reclient.start (cfg : ReclientConfig) : IO Reclient := do
  let (service, insecure) := if cfg.endpoint.startsWith "grpcs://" then
    ((cfg.endpoint.drop 8).toString, false) else ((cfg.endpoint.drop 7).toString, true)
  let mut auth := #[]
  if insecure then auth := #["--service_no_security"]
  else
    let some helper := cfg.credentialsHelper?
      | throw (IO.userError "set LAKE_REMOTE_EXEC_CREDENTIALS_HELPER to use a TLS build service")
    auth := #[s!"--credentials_helper={← IO.FS.realPath helper}", "--use_external_auth_token"]
    if let some ca := cfg.caCert? then auth := auth.push s!"--tls_ca_cert={← IO.FS.realPath ca}"
  let binDir ← IO.FS.realPath cfg.binDir
  let rewrapper := binDir / "rewrapper"
  let wrapperDigest ← sha256File rewrapper
  let root ← proxyTempDir
  try
    let socket := s!"unix://{root / "r"}"
    let logDir ← match cfg.logDir? with
      | some dir =>
        let dir := dir / root.fileName.getD "lake-reclient"
        IO.FS.createDirAll dir
        IO.FS.writeFile (dir / "reproxy.socket") ((root / "r").toString ++ "\n")
        IO.FS.realPath dir
      | none => pure root
    let bootstrap := binDir / "bootstrap"
    let casFlags := #[s!"--service={service}", s!"--instance={cfg.instanceName}"] ++ auth
    let out ← runProgram bootstrap #[
      s!"--server_address={socket}", s!"--re_proxy={binDir / "reproxy"}",
      s!"--output_dir={logDir}", s!"--log_dir={logDir}", "--service_no_auth"]
      (#[ ("RBE_server_address", some socket), ("RBE_service", some service),
          ("RBE_instance", some cfg.instanceName),
          ("RBE_service_no_security", some (toString insecure)), ("RBE_enable_deps_cache", some "false"),
          ("RBE_remote_disabled", some "false"), ("RBE_proxy_log_dir", some logDir.toString),
          ("RBE_log_dir", some logDir.toString),
          ("RBE_cfg", none), ("FLAG_cfg", none)] ++
        auth.filterMap fun flag => do
          let start ← (flag.drop 2).toString.splitOn "=" |>.head?
          let v := if flag.contains '=' then (flag.drop (start.length + 3)).toString else "true"
          return ("RBE_" ++ start, some v))
    if out.exitCode != 0 then throw (IO.userError s!"starting reproxy: {out.stderr}")
    return {
      root, logDir, socket, bootstrap, rewrapper
      remotetool := binDir / "remotetool"
      wrapperDigest := toString wrapperDigest
      casFlags
      logLaunches := cfg.logDir?.isSome
      nextFetch := ← IO.mkRef 0
    }
  catch err =>
    IO.FS.removeDirAll root
    throw err

private def remoteName (name : String) : IO FilePath := do
  let path := FilePath.mk name
  if path.isAbsolute || (name.splitOn "/").any (fun c => c.isEmpty || c == "." || c == "..") ||
      name.contains ',' || name.contains ';' || name.contains '\n' || name.contains '\r' then
    throw (IO.userError s!"invalid reclient path: {name}")
  return path

private def writeMode (path : FilePath) (executable : Bool) : IO Unit := do
  let owner : IO.AccessRight := {read := true, write := true, execution := executable}
  let other : IO.AccessRight := {read := true, execution := executable}
  IO.setAccessRights path ⟨owner, other, other⟩

private def fetchBlob (r : Reclient) (digest : Digest) (path : FilePath) : IO IO.Process.Output :=
  runProgram r.remotetool (r.casFlags ++ #["--operation=download_blob", s!"--digest={digest}",
    s!"--path={path}", "--overwrite", s!"--log_dir={r.logDir}", "--rpc_timeouts=default=30s"])
    #[("RBE_cfg", none), ("FLAG_cfg", none)]

/-- Download and check a blob before replacing its destination. -/
public def Reclient.download (r : Reclient) (digest : Digest) (file : FilePath)
    (executable : Bool) : IO (Except String Unit) := do
  let parent := file.parent.getD "."
  IO.FS.createDirAll parent
  let serial ← r.nextFetch.modifyGet fun n => (n, n + 1)
  let scratch := parent / s!".{r.root.fileName.getD "reclient"}-{serial}"
  IO.FS.createDir scratch
  let temp := scratch / "blob"
  try
    let out ← fetchBlob r digest temp
    if out.exitCode != 0 then return .error out.stderr
    let data ← temp.metadata
    let actual ← sha256File temp
    if actual.hex != digest.hash || data.byteSize != digest.size.toUInt64 then
      return .error s!"downloaded {file} does not match {digest}"
    writeMode temp executable
    IO.FS.rename temp file
    if r.logLaunches then
      let line := s!"lake: fetched {file} ({digest.size} bytes, {digest})"
      IO.FS.writeFile (r.logDir / s!"fetch-{serial}.log") (line ++ "\n")
      IO.eprintln line
    return .ok ()
  finally
    IO.FS.removeDirAll scratch

public inductive ReclientInputBody
  | file (path : FilePath) (executable? : Option Bool := none)
  | text (bytes : ByteArray) (executable : Bool)
  | digest (digest : Digest)

public structure ReclientInput where
  rel : String
  body : ReclientInputBody

public structure ReclientAction where
  argv : Array String
  env : Array (String × String)
  platform : String
  timeoutSecs : Nat
  inputs : Array ReclientInput
  inputDirs : Array String
  outputs : Array String
  skipCache : Bool := false
  invocationId : String := ""
  target : String := ""

public structure ReclientResult where
  output : IO.Process.Output
  actionLog : Except String ReclientLog
  missing : Array Digest

private def outputDirs (a : ReclientAction) : Array String := Id.run do
  let mut dirs := a.inputDirs
  for name in a.outputs do
    let some parent := (FilePath.mk name).parent | continue
    let dir := parent.toString
    unless dir.isEmpty || dir == "." || dirs.contains dir ||
        a.inputs.any (·.rel.startsWith (dir ++ "/")) do
      dirs := dirs.push dir
  return dirs

private def runStaged (r : Reclient) (a : ReclientAction) (temp : FilePath) : IO ReclientResult := do
  let pending := temp / "input"
  let wdLabel := "w"
  let cwd := pending / wdLabel
  IO.FS.createDirAll cwd
  let mut physical := #[]
  let mut fileNames : Std.HashSet String := {}
  let mut virtualDigests := #[]
  let virtualList := temp / "virtual-inputs"
  let virtual ← IO.FS.Handle.mk virtualList .write
  let mut seed := ""
  for dir in outputDirs a do
    IO.FS.createDirAll (cwd / (← remoteName dir))
    physical := physical.push s!"{wdLabel}/{dir}"
    seed := seed ++ s!"directory {dir}\n"
  for i in a.inputs do
    if fileNames.contains i.rel then
      throw (IO.userError s!"duplicate reclient input path: {i.rel}")
    fileNames := fileNames.insert i.rel
    let rel := s!"{wdLabel}/{i.rel}"
    let dest := cwd / (← remoteName i.rel)
    let write (data : ByteArray) (executable : Bool) := do
      IO.FS.createDirAll dest.parent.get!
      IO.FS.writeBinFile dest data
      writeMode dest executable
      return s!"{sha256Bytes data} {executable}"
    let contents ← match i.body with
      | .digest d =>
        virtual.putStrLn s!"path={rel},digest={d}"
        virtualDigests := virtualDigests.push (rel, d)
        pure ""
      | .text bytes executable =>
        physical := physical.push rel
        write bytes executable
      | .file file executable? =>
        physical := physical.push rel
        let executable ← match executable? with
          | some v => pure v
          | none =>
            let mode ← Lean.ModuleUsage.fileMode file
            pure ((mode.getD 0 &&& 0x40) != 0)
        write (← IO.FS.readBinFile file) executable
    unless contents.isEmpty do seed := seed ++ s!"file {rel} {contents}\n"
  let mut outputs := #[]
  for output in a.outputs do
    let _ ← remoteName output
    outputs := outputs.push s!"{wdLabel}/{output}"
  virtual.flush
  if a.inputs.isEmpty && physical.isEmpty then
    physical := #[wdLabel]
  let physicalList := temp / "input-paths"
  let inlinePhysical ← do
    let handle ← IO.FS.Handle.mk physicalList .write
    let mut inlinePaths := #[]
    for rel in physical do
      if rel.any Char.isWhitespace then
        inlinePaths := inlinePaths.push rel
      else
        handle.putStrLn rel
    handle.flush
    pure inlinePaths
  let root := temp / (sha256Bytes seed.toUTF8).hex
  IO.FS.rename pending root
  let log := if r.logLaunches then r.logDir / (temp.fileName.getD "action" ++ ".log") else temp / "action.log"
  let args := #[s!"--server_address={r.socket}", "--exec_strategy=remote", "--offline=false", "--compare=false",
    s!"--exec_root={root}", s!"--inputs={String.intercalate "," inlinePhysical.toList}",
    s!"--input_list_paths={physicalList}",
    "--virtual_inputs=", s!"--virtual_inputs_list_paths={virtualList}",
    s!"--output_files={String.intercalate "," outputs.toList}", "--output_directories=", "--log_env=false",
    s!"--env_var_allowlist={String.intercalate "," (a.env.map (·.1)).toList}", s!"--platform={a.platform}",
    s!"--exec_timeout={a.timeoutSecs}s", s!"--reclient_timeout={a.timeoutSecs + 30}s",
    s!"--remote_accept_cache={!a.skipCache}", "--download_outputs=false", "--download_regex=",
    s!"--invocation_id={a.invocationId}", "--tool_name=lake", s!"--command_id={a.target}",
    s!"--action_log={log}", s!"--log_dir={r.logDir}", "--"] ++ a.argv
  if r.logLaunches then
    let line := s!"lake: launching {r.rewrapper} sha256:{r.wrapperDigest} for {a.target} (exec_root={root})"
    IO.FS.writeFile (log.addExtension "launch") (line ++ "\n")
    IO.eprintln line
  let output ← outputProc {
    cmd := r.rewrapper.toString, args, cwd := some (root / wdLabel)
    env := (a.env.map fun (name, value) => (name, some value)) ++ #[("RBE_cfg", none), ("FLAG_cfg", none)]
  }
  let actionLog ← match ← (IO.FS.readFile log).toBaseIO with
    | .ok contents => pure (parseReclientLog contents)
    | .error err => pure (.error s!"rewrapper did not write an action log: {err}")
  let missing := if output.exitCode == 0 then #[] else Id.run do
    let text := output.stderr ++ (actionLog.toOption.map (·.message)).getD ""
    if text.contains "no such file or directory" then
      return virtualDigests.filterMap fun (p, d) => if text.contains p then some d else none
    if text.contains "NOT_FOUND" then
      return virtualDigests.filterMap fun (_, d) => if text.contains d.hash then some d else none
    return #[]
  return {output, actionLog, missing}

/-- A fresh execution root keeps the proxy's absolute-path metadata cache valid across source edits. -/
public def Reclient.run (r : Reclient) (a : ReclientAction) : IO ReclientResult := do
  let temp ← IO.FS.createTempDir
  try
    runStaged r a temp
  finally
    -- The proxy can remove its own temporary files after rewrapper returns.
    removeDirAllIfExists temp
