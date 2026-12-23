/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Data.Json
public import Lake.Config.Env
import Lake.Util.Sha256
import Init.Data.String.Legacy
import Init.Data.String.TakeDrop
import Init.Data.String.Search
import Init.Data.Array.QSort

/-! # The key of a resident Lake process

A resident process serves the builds of one workspace whose client has the same key: the same
environment (less the variables of `ignoredVars`), limits, ignored signals and toolchain, and the
same Lake build (`lakeBuildFiles`).
-/

open System Lean

namespace Lake.Resident

/-- A file's identity: its device, inode, size, and modification and change times (in nanoseconds). -/
public structure FileId where
  dev : UInt64
  ino : UInt64
  size : UInt64
  mtime : Int
  ctime : Int
  deriving BEq, Inhabited

def nanos (t : IO.FS.SystemTime) : Int :=
  t.sec * 1000000000 + t.nsec.toNat

/-- The identity of the file at `path` (following links), or `none` where it does not exist. -/
public def fileId? (path : FilePath) : BaseIO (Option FileId) := do
  match ← path.metadata.toBaseIO with
  | .ok md => return some {
      dev := md.device, ino := md.inode, size := md.byteSize
      mtime := nanos md.modified, ctime := nanos md.statusChanged
    }
  | .error _ => return none

public def FileId.toJsonFields (id : FileId) : List (String × Json) :=
  [("dev", toJson id.dev.toNat), ("ino", toJson id.ino.toNat), ("size", toJson id.size.toNat),
    ("mtime", toJson id.mtime), ("ctime", toJson id.ctime)]

public def FileId.fromJson? (j : Json) : Except String FileId := do
  return {
    dev := (← j.getObjValAs? Nat "dev").toUInt64
    ino := (← j.getObjValAs? Nat "ino").toUInt64
    size := (← j.getObjValAs? Nat "size").toUInt64
    mtime := ← j.getObjValAs? Int "mtime"
    ctime := ← j.getObjValAs? Int "ctime"
  }

/-- The identity of an optional file, `null` where it does not exist. -/
public def fileIdJson (id? : Option FileId) : Json :=
  match id? with
  | some id => Json.mkObj id.toJsonFields
  | none => Json.null

/-- A file of a Lake build (`lakeBuildFiles`). -/
public structure LakeBuildFile where
  path : String
  id : FileId
  deriving BEq, Inhabited

/-- The path of a line of `/proc/<pid>/maps`: its sixth field on, which may hold spaces. -/
def mappedPath? (line : String) : Option String :=
  let fields := (line.splitOn " ").filter (!·.isEmpty)
  if fields.length < 6 then none else some (" ".intercalate (fields.drop 5))

/--
The paths of the Lake build whose executable's real path is `exe`, from the text `maps` of its
process's `/proc/<pid>/maps`: `exe` and each mapped file that lies under the executable's install
prefix (the parent of its `bin` directory), sorted. For a release's stub `lake`, these are `bin/lake`
and the shared libraries of `lib`; for a static `lake`, its executable alone.
-/
public def lakeBuildPaths (exe : FilePath) (maps : String) : Array String := Id.run do
  let pfx := ((exe.parent.bind (·.parent)).map (·.toString)).getD exe.toString
  let mut paths : Array String := #[exe.toString]
  for line in maps.splitOn "\n" do
    if let some path := mappedPath? line then
      if path.startsWith (pfx ++ "/") && !paths.contains path then
        paths := paths.push path
  return paths.qsort (· < ·)

/-- The files of this process's Lake build (`lakeBuildPaths` of `/proc/self/exe` and `/proc/self/maps`). -/
public def lakeBuildFiles : IO (Array LakeBuildFile) := do
  let exe ← IO.FS.realPath (← IO.appPath)
  let maps := match ← (IO.FS.readFile "/proc/self/maps").toBaseIO with
    | .ok text => text
    | .error _ => ""
  (lakeBuildPaths exe maps).filterMapM fun (path : String) =>
    return (← fileId? (FilePath.mk path)).map fun id => {path, id}

public def LakeBuildFile.toJsonFields (f : LakeBuildFile) : List (String × Json) :=
  ("path", Json.str f.path) :: f.id.toJsonFields

public def LakeBuildFile.fromJson? (j : Json) : Except String LakeBuildFile := do
  return {path := ← j.getObjValAs? String "path", id := ← FileId.fromJson? j}

/-- The options of a `lake build` command line that the resident process reads (a client reads `ClientOptions`). -/
public structure BuildOptions where
  /-- The workspace root: the real path that `mkLoadConfig` gives. -/
  wsDir : FilePath
  /-- The `Lake.Env` that the command line's build computes. -/
  lakeEnv : Lake.Env
  /-- `-d` / `--dir`, where given. -/
  rootDir? : Option FilePath
  /-- `-f` / `--file`, where given. -/
  configFile? : Option FilePath
  /-- The `-K` settings. -/
  configOpts : Array (String × String)
  /-- Each `--packages` file, as given. -/
  packagesFiles : Array FilePath
  /-- Not `--keep-toolchain`. -/
  updateToolchain : Bool
  /-- `-R` (`--reconfigure`). -/
  reconfigure : Bool
  /-- `--update`. -/
  updateDeps : Bool

/-- Whether two command lines give the load the same options (the load is not the same with `-R` or `--update`). -/
public def BuildOptions.sameLoad (a b : BuildOptions) : Bool :=
  a.wsDir == b.wsDir && a.rootDir? == b.rootDir? && a.configFile? == b.configFile? &&
  a.configOpts == b.configOpts && a.packagesFiles == b.packagesFiles &&
  a.updateToolchain == b.updateToolchain && !a.reconfigure && !a.updateDeps &&
  !b.reconfigure && !b.updateDeps

/-- Variables that affect reporting or test scheduling, but no build result. -/
public def builtinIgnored : Array String :=
  #["PI_TOOL_CALL_ID", "_", "OLDPWD", "PWD", "SHLVL", "LAKE_RESIDENT_WATCH_LOG", "LAKE_RESIDENT_WATCH_DRAIN_HOLD",
    "LAKE_RESIDENT_WATCH_NO_DTYPE", "LAKE_RESIDENT_WATCH_HOLD_WALK", "LAKE_RESIDENT_WATCH_HOLD_CHECK",
    "LAKE_RESIDENT_WATCH_HOLD_NOTIFY", "LAKE_RESIDENT_WATCH_HOLD_RETIRED", "LAKE_RESIDENT_WATCH_HOLD_KEEP",
    "LAKE_RESIDENT_HOLD_LOAD", "LAKE_RESIDENT_HOLD_EXIT", "LAKE_RESIDENT_FAIL_ACCEPT", "LAKE_LINK_CARRY_LOG"]

/-- The names of a `LAKE_RESIDENT_ENV_IGNORE` value `list`: comma-separated, trimmed, the empty ones left out. -/
public def envIgnoreNames (list : String) : Array String :=
  (list.splitOn ",").foldl (init := #[]) fun names name =>
    let name := name.trimAscii.toString
    if name.isEmpty then names else names.push name

/-- The variables that the key leaves out: `builtinIgnored` and those `LAKE_RESIDENT_ENV_IGNORE` names. -/
public def ignoredVars (env : Array (String × String)) : Array String :=
  match env.find? (·.1 == "LAKE_RESIDENT_ENV_IGNORE") with
  | some (_, list) => builtinIgnored ++ envIgnoreNames list
  | none => builtinIgnored

/-- What a resident process and its clients must share, but for the workspace and the Lake build. -/
public structure Key where
  /-- The environment, less `ignoredVars`, sorted by name. -/
  env : Array (String × String)
  /-- The text of `/proc/self/limits`. -/
  limits : String
  /-- The `SigIgn` line of `/proc/self/status`, where the kernel gives one. -/
  sigIgn? : Option String
  /-- The identity of the workspace's `lean-toolchain`. -/
  toolchainFile? : Option FileId
  /-- The Lean sysroot that `findInstall?` gives. -/
  sysroot : String

public def Key.toJson (k : Key) : Json :=
  Json.mkObj [
    ("env", Json.mkObj (k.env.toList.map fun (name, value) => (name, Json.str value))),
    ("limits", Json.str k.limits),
    ("sigIgn", Lean.toJson k.sigIgn?),
    ("toolchain", Json.mkObj [("file", fileIdJson k.toolchainFile?), ("sysroot", Json.str k.sysroot)])
  ]

/-- The key's hash, which the record and the `hello` carry. -/
public def Key.hash (k : Key) : String :=
  (sha256Bytes k.toJson.compress.toUTF8).hex

/-- The key that the JSON `j` of `Key.toJson` gives. -/
public def Key.fromJson? (j : Json) : Except String Key := do
  let env ← (← (← j.getObjVal? "env").getObj?).toArray.mapM fun (name, value) => do return (name, ← value.getStr?)
  let toolchain ← j.getObjVal? "toolchain"
  let toolchainFile? ← match toolchain.getObjValD "file" with
    | .null => pure none
    | file => some <$> FileId.fromJson? file
  return {
    env, limits := ← j.getObjValAs? String "limits", sigIgn? := ← j.getObjValAs? (Option String) "sigIgn"
    toolchainFile?, sysroot := ← toolchain.getObjValAs? String "sysroot"
  }

/-- The 32 bytes of the digest `d`. -/
def digestBytes (d : Sha256) : ByteArray := Id.run do
  -- The digits are lowercase: `0`-`9` are 48-57 and `a`-`f` 97-102
  let nibble (c : UInt8) : UInt8 := if c ≤ 57 then c - 48 else c - 87
  let digits := d.hex.toUTF8
  let mut out := ByteArray.emptyWithCapacity (digits.size / 2)
  for i in [0:digits.size / 2] do
    out := out.push (16 * nibble digits[2 * i]! + nibble digits[2 * i + 1]!)
  return out

/-- The HMAC-SHA256 of `msg` under `key` (RFC 2104), in hexadecimal. -/
public def hmacSha256 (key msg : ByteArray) : String :=
  let key := if key.size > 64 then digestBytes (sha256Bytes key) else key
  let pad (b : UInt8) : ByteArray := Id.run do
    let mut out := ByteArray.emptyWithCapacity 64
    for i in [0:64] do
      out := out.push (key[i]?.getD 0 ^^^ b)
    return out
  (sha256Bytes (pad 0x5c ++ digestBytes (sha256Bytes (pad 0x36 ++ msg)))).hex

/-- The digest of each part of the key `k` under `secret` (`hmacSha256`), which only a resident process and its clients
read: each variable of `env` by its name, then `limits`, `sigIgn`, `toolchainFile` and `sysroot`. Without the secret, a
digest tells nothing of its value; with it, a client can tell which parts of its key differ from a process's. -/
public def Key.partDigests (k : Key) (secret : String) : Json :=
  let mac (part value : String) := Json.str (hmacSha256 secret.toUTF8 s!"{part}\x00{value}".toUTF8)
  Json.mkObj [
    ("env", Json.mkObj (k.env.toList.map fun (name, value) => (name, mac s!"env\x00{name}" value))),
    ("limits", mac "limits" k.limits), ("sigIgn", mac "sigIgn" (Lean.toJson k.sigIgn?).compress),
    ("toolchainFile", mac "toolchainFile" (fileIdJson k.toolchainFile?).compress), ("sysroot", mac "sysroot" k.sysroot)
  ]

/-- What differs between a process's key part digests `process` and a client's `client` (`Key.partDigests`, under the
same secret): the parts whose digests differ (`parts`), and the variables of the environment, by name, whose digests
differ (`envDiffer`), that the client adds (`envAdded`) and that it lacks (`envMissing`). It names no value. -/
public def keyPartsDiff (process client : Json) : Json :=
  let names (j : Json) : Array String := match j.getObjValD "env" with
    | .obj kvs => kvs.toArray.map (·.1)
    | _ => #[]
  let digest (j : Json) (name : String) : Option Json := ((j.getObjValD "env").getObjVal? name).toOption
  let differ := (names client).filter fun n => (digest process n).any (some · != digest client n)
  let added := (names client).filter fun n => (digest process n).isNone
  let missing := (names process).filter fun n => (digest client n).isNone
  let parts := (if differ.isEmpty && added.isEmpty && missing.isEmpty then #[] else #["env"]) ++
    #["limits", "sigIgn", "toolchainFile", "sysroot"].filter fun p => process.getObjValD p != client.getObjValD p
  Json.mkObj [("parts", Lean.toJson parts), ("envDiffer", Lean.toJson differ), ("envAdded", Lean.toJson added),
    ("envMissing", Lean.toJson missing)]

/-- The `SigIgn` line of the text `status` of a `/proc/<pid>/status`, where the kernel gives one. -/
public def sigIgnOf? (status : String) : Option String :=
  (status.splitOn "\n").find? (·.startsWith "SigIgn:")

/-- The key of this process, with the environment `env`, for the workspace `wsDir`. -/
public def readKey (env : Array (String × String)) (wsDir sysroot : FilePath) : BaseIO Key := do
  let ignored := ignoredVars env
  let env := env.filter (!ignored.contains ·.1) |>.qsort (·.1 < ·.1)
  let limits := match ← (IO.FS.readFile "/proc/self/limits").toBaseIO with
    | .ok text => text
    | .error _ => ""
  let sigIgn? := match ← (IO.FS.readFile "/proc/self/status").toBaseIO with
    | .ok text => sigIgnOf? text
    | .error _ => none
  return {
    env, limits, sigIgn?
    toolchainFile? := ← fileId? (wsDir / "lean-toolchain")
    sysroot := sysroot.toString
  }

end Lake.Resident
