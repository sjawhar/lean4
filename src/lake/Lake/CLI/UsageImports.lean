/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Init.System.IO
public import Lake.Config.Workspace
import Init.Data.String.Legacy
import Lake.Build.InitFacets
import Lake.Build.Module
import Lake.Build.ModuleTimes
import Lake.Config.LeanExe
import Lake.Config.LeanLib
import Lake.Config.Module
import Lake.Util.IO
import Lake.Util.Git
import Lean.Parser.Module
import Lake.Build.UsageCutoff
import Lake.Build.UsagePack
import Lake.Config.InstallPath
import Lake.Util.Sha256
import Lean.Data.Json
import Lean.Environment
import Lean.Util.ModuleUsage
import Lean.Util.Path
import Std.Data.HashMap
import Std.Data.HashSet
import Std.Internal.UV.Signal
import Std.Sync.Mutex
import Init.Data.String.TakeDrop

/-! # `lake usage-imports`: an import minimizer from usage-cutoff records

`project` turns the `.usage` and `.resolved` records of one chunk of modules into read sets, each bound to the digests
the compile's `DIGESTS` gives for its records; `analyze` proposes, over all read sets and the header graph, which imports
each analyzed legacy module can drop and which imports replace them; `verify` builds the workspace with and without the
proposals and keeps those that change no output but the edited headers. `INTERFACE.md` at the repository root is the
contract of the three: the files, the exit codes and the rule.
-/

open Lean System

namespace Lake.UsageImports

/-! ## Names, JSON and problems -/

/-- A name as the JSON array of its components (`Lean.ModuleUsage.nameToJson`). -/
def nameJson (n : Name) : Json := ModuleUsage.nameToJson n

/-- A name from the JSON array of its components, root first, each a string or a number. -/
def nameOfJson (j : Json) (anonymous := false) : Except String Name := do
  let cs ← j.getArr?
  if cs.isEmpty && !anonymous then throw s!"expected a name (a nonempty array of components), got {j.compress}"
  cs.foldlM (init := Name.anonymous) fun p c => match c with
    | .str s => pure (Name.mkStr p s)
    | .num _ => do return Name.mkNum p (← fromJson? (α := Nat) c)
    | _ => throw s!"expected a name component (a string or a number), got {c.compress}"

/-- The value of field `k` of the object `j`, which must have it. -/
def field (j : Json) (k : String) : Except String Json :=
  match j.getObjVal? k with
  | .ok v => .ok v
  | .error _ => .error s!"no field `{k}` in {(j.compress.take 200).copy}"

/-- The string of field `k`, or `none` if `j` has no such field or it is `null`. -/
def optStr (j : Json) (k : String) : Except String (Option String) :=
  match j.getObjValD k with
  | .null => .ok none
  | v => some <$> v.getStr?

def namesOfJson (j : Json) : Except String (Array Name) := do
  (← j.getArr?).mapM nameOfJson

def namesJson (ns : Array Name) : Json := .arr (ns.map nameJson)

/-- A name order for output files, independent of hashing. -/
def nameLt (a b : Name) : Bool := Name.cmp a b == .lt

/-- `ns` sorted by `nameLt`, each name once. -/
def sortedNames (ns : Array Name) : Array Name :=
  (ns.qsort nameLt).foldl (init := #[]) fun acc n => if acc.back? == some n then acc else acc.push n

/-- An error row: the module it is about, if any, and why. -/
structure Problem where
  module? : Option Name
  reason : String
  deriving Inhabited

def Problem.toJson (p : Problem) : Json :=
  Json.mkObj [("module", p.module?.elim .null nameJson), ("reason", .str p.reason)]

/-- The problem `reason` of module `m`. -/
def Problem.of (m : Name) (reason : String) : Problem := { module? := some m, reason }

/-- Writes `text` to `out?`, or to standard output. -/
def emit (out? : Option FilePath) (text : String) : IO Unit :=
  match out? with
  | some p => IO.FS.writeFile p text
  | none => IO.print text

/-- Reads the JSON file at `path`, as `what`. -/
def readJsonFile (what : String) (path : FilePath) : IO Json := do
  let text ← try IO.FS.readFile path catch e => throw <| IO.userError s!"cannot read the {what} {path}: {e}"
  match Json.parse text with
  | .ok j => return j
  | .error e => throw <| IO.userError s!"the {what} {path} is not JSON: {e}"

/-- The modules of a file of version 1. -/
def modulesOf (what : String) (path : FilePath) (j : Json) : Except String (Array Json) := do
  match j.getObjValD "version" with
  | .num 1 => pure ()
  | v => throw s!"the {what} {path} has version {v.compress}, not 1"
  (← field j "modules").getArr?

/-! ## `project` -/

/-- One row of a chunk manifest. -/
structure ChunkRow where
  name : Name
  usage : FilePath
  resolved : FilePath
  /-- The compile's `DIGESTS` file, or the two digests it gives, literally. -/
  digests : Sum FilePath (String × String)
  moduleDigest? : Option String
  /-- The gate's usage verdict for this module in this build: its line (`result`) and its spec. -/
  verdict? : Option (FilePath × FilePath) := none

def ChunkRow.ofJson (j : Json) : Except String ChunkRow := do
  let name ← nameOfJson (← field j "name")
  let some usage ← optStr j "usage" | throw s!"{name}: no `usage`"
  let some resolved ← optStr j "resolved" | throw s!"{name}: no `resolved`"
  let digests : Sum FilePath (String × String) ←
    match ← optStr j "digests", ← optStr j "usageDigest", ← optStr j "resolvedDigest" with
    | some p, none, none => pure (.inl ⟨p⟩)
    | none, some u, some r => pure (.inr (u, r))
    | _, _, _ => throw s!"{name}: a row gives `digests`, or both `usageDigest` and `resolvedDigest`"
  let verdict? : Option (FilePath × FilePath) ← match j.getObjValD "verdict" with
    | .null => pure none
    | v => do
      let some result ← optStr v "result" | throw s!"{name}: its `verdict` has no `result`"
      let some spec ← optStr v "spec" | throw s!"{name}: its `verdict` has no `spec`"
      pure (some (⟨result⟩, ⟨spec⟩))
  return { name, usage := ⟨usage⟩, resolved := ⟨resolved⟩, digests, moduleDigest? := ← optStr j "moduleDigest",
           verdict? }

/-- A file's digest as machcsl-riscv's `DIGESTS` gives one (`lean_messages.py` `file_digest`): the SHA-256 of the
bytes in 64 lowercase hex digits, a colon, and the size in bytes in decimal. -/
def fileDigestOf (bytes : ByteArray) : String := s!"{(sha256Bytes bytes).hex}:{bytes.size}"

/-- The bytes of the record at the sidecar path `path`, from its pack if there is one (`UsagePack.readSidecar`). -/
def readRecord (what : String) (path : FilePath) : ExceptT String IO ByteArray := do
  match ← (UsagePack.readSidecar path : IO _) with
  | .found bytes _ _ => return bytes
  | .absent => throw s!"no {what} at {path}"
  | .invalid pack reason => throw s!"no readable {what}: its pack {pack} is invalid: {reason}"

/-- The `usage` and `resolved` digests the row binds its records to, and the digest of its `DIGESTS` file if it names
one. -/
def ChunkRow.bindings (row : ChunkRow) : ExceptT String IO (String × String × Option String) := do
  match row.digests with
  | .inr (u, r) => return (u, r, none)
  | .inl p =>
    let bytes ← match ← (IO.FS.readBinFile p).toBaseIO with
      | .ok bytes => pure bytes
      | .error e => throw s!"no DIGESTS at {p}: {e}"
    let some text := String.fromUTF8? bytes | throw s!"its DIGESTS {p} is not UTF-8"
    let .ok j := Json.parse text | throw s!"its DIGESTS {p} is not JSON"
    match j.getObjValAs? String "usage", j.getObjValAs? String "resolved" with
    | .ok u, .ok r => return (u, r, some (fileDigestOf bytes))
    | _, _ => throw s!"its DIGESTS {p} has no `usage` and `resolved` digests"

/-- The components of a module name in Lean's string form (`Name.toString`), as machcsl-riscv's gate reads one
(tools/usage_cutoff/UsageVerdict.lean `nameComponents`): joined by `.`, a component that is no plain identifier between
`«` and `»`. `none` for an empty name or component, a lone `«` or `»`, or an escape that does not end a component. -/
partial def nameComponents (cs : List Char) (acc : Array String := #[]) : Option (Array String) :=
  match cs with
  | '«' :: rest =>
    match rest.span (· != '»') with
    | (inside, ['»']) => some (acc.push (String.ofList inside))
    | (inside, '»' :: '.' :: more@(_ :: _)) => nameComponents more (acc.push (String.ofList inside))
    | _ => none
  | _ =>
    match cs.span (· != '.') with
    | ([], _) => none
    | (plain, after) =>
      if plain.contains '«' || plain.contains '»' then none else
      match after with
      | [] => some (acc.push (String.ofList plain))
      | _ :: more@(_ :: _) => nameComponents more (acc.push (String.ofList plain))
      | _ => none

/-- Whether the gate's verdict of the row certifies a keep of the records it binds (`usageDigest`, `resolvedDigest`,
and the `DIGESTS` file's digest `digestsDigest?`): `false` without a verdict or for a `compile: …` line, an error for any
other line, or for a `keep` whose spec names another module or other records (`INTERFACE.md`, Revision 5). The line
carries no digest: the gate's own inputs bind it to this build, and its spec to the records it decided on. -/
def ChunkRow.verdictKeeps (row : ChunkRow) (usageDigest resolvedDigest : String) (digestsDigest? : Option String) :
    ExceptT String IO Bool := do
  let some (result, spec) := row.verdict? | return false
  let line ← match ← (IO.FS.readFile result).toBaseIO with
    | .ok line => pure line
    | .error e => throw s!"no verdict at {result}: {e}"
  if line.startsWith "compile: " then return false
  unless line == "keep\n" || line == "keep" do
    throw s!"its verdict {result} is neither `keep` nor `compile: <reason>`"
  let text ← match ← (IO.FS.readFile spec).toBaseIO with
    | .ok text => pure text
    | .error e => throw s!"no verdict spec at {spec}: {e}"
  let .ok j := Json.parse text | throw s!"its verdict spec {spec} is not JSON"
  let chars (s : String) : List Char := (s.foldl (fun (acc : Array Char) c => acc.push c) #[]).toList
  let module? := ((j.getObjValD "module").getStr?.toOption.bind (nameComponents <| chars ·)).map
    (·.foldl Name.mkStr .anonymous)
  unless module? == some row.name do
    throw s!"its keep verdict is for another module ({(j.getObjValD "module").compress}): a verdict for other inputs"
  let mut entry : Std.HashMap String String := {}
  for e in (j.getObjValD "entry").getArr?.toOption.getD #[] do
    if let .ok #[.str k, .str d] := e.getArr? then entry := entry.insert k d
  unless entry["usage"]? == some usageDigest && entry["resolved"]? == some resolvedDigest do
    throw "its keep verdict's entry names other records than these: a verdict for other inputs"
  if let some d := digestsDigest? then
    unless entry["digests"]? == some d do
      throw "its keep verdict's entry names another DIGESTS file than this: a verdict for other inputs"
  return true

/-- Why a record may miss a read, if it may. -/
def incompleteness? (u : UsageSidecar) : Option String :=
  if u.noskip then some "its record sets noskip"
  else if !u.sealedReadsComplete then some "its record does not hold every read (sealedReadsComplete is false)"
  else if !u.sealedReads.isEmpty then
    some s!"its compile read imported data past the seal ({u.sealedReads.toList.take 3})"
  else none

/-- A projected module: its read set's scalar fields, and its name-valued fields (`lists`, `pairs`, and those of
`provides`), which the read-sets file writes as indices into its table of names (`INTERFACE.md`, Revision 9). -/
structure Projected where
  name : Name
  fields : List (String × Json)
  lists : List (String × Array Name)
  pairs : List (String × Array (Name × Name))
  provLists : List (String × Array Name)
  provPairs : List (String × Array (Name × Name))
  /-- Whether the module gives a non-local attribute to a declaration its record places in no module (`attributesOf`). -/
  attributesToolchain : Bool

/-- The modules that declare the imported declarations to which the module gives a non-local attribute (its `indirect`
list, `Lean.ModuleUsage.ownIndirect`), as its record's `found` and `used` place them, sorted; and whether one of those
declarations has no module there, as a declaration of a toolchain module has not (a toolchain `.olean` carries no usage
digests). A lookup of the declaration by name, such as `Meta.getInstancePriority?`, can read what the module gives it
(`INTERFACE.md`, the rule). -/
def attributesOf (u : UsageSidecar) : Array Name × Bool := Id.run do
  if u.indirect.isEmpty then return (#[], false)
  let targets : Std.HashSet Name := u.indirect.foldl (·.insert ·) {}
  let mut mods : Std.HashSet Name := {}
  let mut placed : Std.HashSet Name := {}
  for (m, n, _) in u.found do
    if targets.contains n then
      mods := mods.insert m
      placed := placed.insert n
  for (m, cs) in u.used do
    for (n, _) in cs do
      if targets.contains n then
        mods := mods.insert m
        placed := placed.insert n
  return (sortedNames mods.toArray, u.indirect.any (!placed.contains ·))

/-- The read set of one module, checked against its bindings. -/
def project (row : ChunkRow) : ExceptT String IO Projected := do
  let (usageDigest, resolvedDigest, digestsDigest?) ← row.bindings
  let usageBytes ← readRecord ".usage" row.usage
  let got := fileDigestOf usageBytes
  unless got == usageDigest do
    throw s!"its .usage {row.usage} has the digest {got}, not the one its compile's DIGESTS gives ({usageDigest}): \
      a stale record"
  let resolvedBytes ← readRecord ".resolved" row.resolved
  let got := fileDigestOf resolvedBytes
  unless got == resolvedDigest do
    throw s!"its .resolved {row.resolved} has the digest {got}, not the one its compile's DIGESTS gives \
      ({resolvedDigest}): a stale record"
  let u ← match UsageSidecar.parse? usageBytes with
    | .ok (some u) => pure u
    | .ok none => throw s!"its .usage has a format version other than {ModuleUsage.usageVersion}"
    | .error e => throw s!"its .usage does not parse: {e}"
  if let some d := row.moduleDigest? then
    unless d == u.moduleDigest.hex do
      throw s!"its .usage records the moduleDigest {u.moduleDigest.hex}, not {d}: a stale record"
  unless ModuleUsage.Digest.ofBytes resolvedBytes == u.resolvedDigest do
    throw "its .resolved is not the one its .usage records (resolvedDigest)"
  let table ← match ModuleUsage.ResolvedTable.decode? resolvedBytes with
    | .ok t => pure t
    | .error e => throw s!"its .resolved does not decode: {e}"
  /- Two reads of each direct import that go with the import itself: the header's deprecation check reads the import's
  deprecation entry only to warn about it (`checkDeprecatedImports`, src/Lean/Elab/Import.lean:86-101), and the C and
  LLVM emitters read its package only to call its initializer (src/Lean/Compiler/LCNF/EmitC.lean:1014, :1059). The
  record cannot tell them from a read of the same entry by the compile's own code, so every read of these two
  extensions' module entries is left out: a filter's guess, which `verify` checks (`INTERFACE.md`, the rule). -/
  let importBookkeeping : Array Name :=
    #[`Lean.deprecatedModuleExt, .str (.str (.num `_private.Lean.Compiler.ModPkgExt 0) "Lean") "modPkgExt"]
  let mut reads : Std.HashSet Name := {}
  for (m, _) in u.used do reads := reads.insert m
  for (m, _, _) in u.found do reads := reads.insert m
  for (_, m, _, _) in u.readDecls do reads := reads.insert m
  for (e, m, _) in u.readModules do
    unless importBookkeeping.contains e do reads := reads.insert m
  for (m, _) in u.readHeaders do reads := reads.insert m
  for m in u.extra do reads := reads.insert m
  for m? in table.modules do
    if let some m := m? then reads := reads.insert m
  reads := reads.erase row.name
  let keeps ← row.verdictKeeps usageDigest resolvedDigest digestsDigest?
  let mut imports : Array Name := #[]
  for (m, _) in u.importedClosures do imports := imports.push m
  let incomplete? := incompleteness? u
  let (attributes, attributesToolchain) := attributesOf u
  return {
    name := row.name
    fields := [
      ("name", nameJson row.name),
      ("usageDigest", .str usageDigest),
      ("resolvedDigest", .str resolvedDigest),
      ("moduleDigest", .str u.moduleDigest.hex),
      ("complete", .bool incomplete?.isNone),
      ("incomplete", incomplete?.elim .null .str),
      ("verdict", if keeps then .str "keep" else .null),
      ("readAll", .bool (u.foundAll.isSome || u.resolvedAll))]
    lists := [("imports", imports), ("closure", u.digested.map (·.1)), ("reads", reads.toArray),
      ("headers", u.readHeaders.map (·.1)), ("states", u.readStates.map (·.1)),
      ("classes", u.readInstances.map (·.1))]
    pairs := [("scopes", u.readScopes.map fun (e, ns, _) => (e, ns))]
    provLists := [("states", u.extMods.map (·.1)), ("classes", u.extInsts.map (·.1)), ("attributes", attributes)]
    provPairs := [("scopes", u.extScopes.map fun (e, ns, _) => (e, ns))]
    attributesToolchain }

/-- `lake usage-imports project`: exit 0 when every row projected, 2 otherwise. -/
def runProject (manifest : FilePath) (out? : Option FilePath) : IO UInt32 := do
  let j ← readJsonFile "chunk manifest" manifest
  let rows ← IO.ofExcept <| (modulesOf "chunk manifest" manifest j).bind (·.mapM ChunkRow.ofJson)
  let mut projected : Array Projected := #[]
  let mut problems : Array Problem := #[]
  for row in rows do
    match ← (project row).run.toBaseIO with
    | .ok (.ok p) => projected := projected.push p
    | .ok (.error e) => problems := problems.push (.of row.name e)
    | .error e => problems := problems.push (.of row.name (toString e))
  -- Every name of the file once, in one table; each name-valued field holds indices into it, ascending
  let mut all : Std.HashSet Name := {}
  for p in projected do
    for (_, ns) in p.lists ++ p.provLists do
      for n in ns do all := all.insert n
    for (_, ps) in p.pairs ++ p.provPairs do
      for (a, b) in ps do all := (all.insert a).insert b
  let names := sortedNames all.toArray
  let index : Std.HashMap Name Nat := names.foldl (init := {}) fun m n => m.insert n m.size
  let ids (ns : Array Name) : Json :=
    .arr ((ns.map (index[·]!)).qsort (fun a b => a < b)
      |>.foldl (init := #[]) (fun acc k => if acc.back? == some k then acc else acc.push k)
      |>.map toJson)
  let pairIds (ps : Array (Name × Name)) : Json :=
    .arr ((ps.map fun (a, b) => (index[a]!, index[b]!)).qsort (fun x y => x.1 < y.1 || (x.1 == y.1 && x.2 < y.2))
      |>.foldl (init := #[]) (fun acc p => if acc.back? == some p then acc else acc.push p)
      |>.map fun (a, b) => .arr #[toJson a, toJson b])
  let sets := projected.map fun p =>
    Json.mkObj (p.fields ++ p.lists.map (fun (k, ns) => (k, ids ns)) ++ p.pairs.map (fun (k, ps) => (k, pairIds ps)) ++
      [("provides", Json.mkObj (p.provLists.map (fun (k, ns) => (k, ids ns)) ++
        p.provPairs.map (fun (k, ps) => (k, pairIds ps)) ++ [("attributesToolchain", .bool p.attributesToolchain)]))])
  emit out? <| (Json.mkObj [("version", toJson 1), ("names", namesJson names), ("modules", .arr sets),
    ("errors", .arr (problems.map (·.toJson)))]).compress ++ "\n"
  for p in problems do
    IO.eprintln s!"usage-imports project: {p.module?.getD .anonymous}: {p.reason}"
  return if problems.isEmpty then 0 else 2

/-! ## Bit sets over the nodes of the header graph -/

/-- A set of node indices. -/
structure Bits where
  data : ByteArray
  deriving Inhabited

namespace Bits

def zeros (n : Nat) : Bits := Id.run do
  let k := (n + 7) / 8
  let mut b := ByteArray.emptyWithCapacity k
  for _ in [0:k] do b := b.push 0
  return ⟨b⟩

@[inline] def get (s : Bits) (i : Nat) : Bool :=
  (s.data.get! (i / 8) >>> (i % 8).toUInt8) &&& 1 == 1

@[inline] def set (s : Bits) (i : Nat) : Bits :=
  ⟨s.data.set! (i / 8) (s.data.get! (i / 8) ||| ((1 : UInt8) <<< (i % 8).toUInt8))⟩

/-- `s ∪ t`. -/
def union (s t : Bits) : Bits := Id.run do
  let mut d := s.data
  for k in [0:t.data.size] do
    let v := t.data.get! k
    if v != 0 then d := d.set! k (d.get! k ||| v)
  return ⟨d⟩

/-- `s ∪ (a ∩ b)`. -/
def unionInter (s a b : Bits) : Bits := Id.run do
  let mut d := s.data
  for k in [0:a.data.size] do
    let v := a.data.get! k &&& b.data.get! k
    if v != 0 then d := d.set! k (d.get! k ||| v)
  return ⟨d⟩

/-- `s \ t`. -/
def diff (s t : Bits) : Bits := Id.run do
  let mut d := s.data
  for k in [0:s.data.size] do
    let v := d.get! k
    if v != 0 then d := d.set! k (v &&& ~~~(t.data.get! k))
  return ⟨d⟩

/-- `s ∩ t`. -/
def inter (s t : Bits) : Bits := Id.run do
  let mut d := s.data
  for k in [0:s.data.size] do
    let v := d.get! k
    if v != 0 then d := d.set! k (v &&& t.data.get! k)
  return ⟨d⟩

/-- Whether `s ∩ t` is not empty. -/
def meets (s t : Bits) : Bool := Id.run do
  for k in [0:s.data.size] do
    if s.data.get! k &&& t.data.get! k != 0 then return true
  return false

/-- Whether `s` is empty. -/
def isEmpty (s : Bits) : Bool := Id.run do
  for k in [0:s.data.size] do
    if s.data.get! k != 0 then return false
  return true

/-- Whether `s` and `t`, over the same nodes, have the same members. -/
def equal (s t : Bits) : Bool := Id.run do
  for k in [0:s.data.size] do
    if s.data.get! k != t.data.get! k then return false
  return true

/-- The members of `s`, largest first. -/
def toArrayDesc (s : Bits) : Array Nat := Id.run do
  let mut out := #[]
  let mut k := s.data.size
  while k > 0 do
    k := k - 1
    let v := s.data.get! k
    if v != 0 then
      for b' in [0:8] do
        let b := 7 - b'
        if (v >>> b.toUInt8) &&& 1 == 1 then out := out.push (8 * k + b)
  return out

/-- How many members `s` has. -/
def count (s : Bits) : Nat := Id.run do
  let mut c := 0
  for k in [0:s.data.size] do
    let mut v := s.data.get! k
    while v != 0 do
      c := c + 1
      v := v &&& (v - 1)
  return c

end Bits

/-! ## `analyze` -/

/-- One import entry of a header, as `lean --deps-json` gives it. -/
structure Imp where
  module : Name
  all : Bool
  isPublic : Bool
  isMeta : Bool
  deriving Inhabited

def Imp.ofJson (j : Json) : Except String Imp := do
  let bool (k : String) : Except String Bool := do
    let .ok b := (← field j k).getBool? | throw s!"an import's `{k}` is not a boolean: {(j.compress.take 200).copy}"
    return b
  return {
    module := ← nameOfJson (← field j "module")
    all := ← bool "all"
    isPublic := ← bool "public"
    isMeta := ← bool "meta"
  }

/-- A module of the header graph: a manifest entry, or a toolchain module read from the sysroot. -/
structure Node where
  name : Name
  toolchain : Bool
  isModule : Bool
  analyze : Bool
  imports : Array Imp
  /-- The position of its manifest entry, if it has one. -/
  entry? : Option Nat
  /-- The imports its manifest entry pins (`keep`), each with its reason: never proposed for removal. -/
  pins : Array (Name × String) := #[]
  /-- The imports its manifest entry exports (`exports`): they must stay in its reach, through any kept import. -/
  exports : Array Name := #[]
  deriving Inhabited

/-- The manifest entry `e` of module `name`, at position `k`. Every field present must have its type; `analyze`,
`keep` and `exports` may be absent. -/
def Node.ofJson (name : Name) (k : Nat) (e : Json) : Except String Node := do
  let .ok kind := (← field e "kind").getStr? | throw "its `kind` is not a string"
  match kind with
  | "toolchain" =>
    return { name, toolchain := true, isModule := false, analyze := false, imports := #[], entry? := some k }
  | "module" =>
    let .ok isModule := (← field e "isModule").getBool? | throw "its `isModule` is not a boolean"
    let analyze ← match e.getObjValD "analyze" with
      | .null => pure false
      | .bool b => pure b
      | v => throw s!"its `analyze` is {v.compress}, not a boolean"
    let .ok imports := (← field e "imports").getArr? | throw "its `imports` is not an array"
    let imports ← imports.mapM Imp.ofJson
    let pins ← match e.getObjValD "keep" with
      | .null => pure #[]
      | .arr ps => ps.mapM fun p => do
        let .ok reason := (← field p "reason").getStr? | throw "a `keep` entry's `reason` is not a string"
        return (← nameOfJson (← field p "module"), reason)
      | v => throw s!"its `keep` is {v.compress}, not an array"
    let exports ← match e.getObjValD "exports" with
      | .null => pure #[]
      | .arr ns => ns.mapM nameOfJson
      | v => throw s!"its `exports` is {v.compress}, not an array"
    for (m, _) in pins do
      unless imports.any (·.module == m) do throw s!"its keep names {m}, which is not among its effective imports"
    for m in exports do
      unless imports.any (·.module == m) do throw s!"its exports name {m}, which is not among its effective imports"
    return { name, toolchain := false, isModule, analyze, imports, entry? := some k, pins, exports }
  | kind => throw s!"its `kind` is `{kind}`, not `module` or `toolchain`"

/-- A module's read set, as `project` wrote it. -/
structure ReadSet where
  complete : Bool
  incomplete : String
  imports : Array Name
  /-- The recorded closure, by name: the modules with digests when the module compiled (`digested`). -/
  closure : Array Name
  /-- Whether the gate's verdict certified a keep of these records in this build (`INTERFACE.md`, Revision 5). -/
  keep : Bool
  reads : Array Name
  readAll : Bool
  states : Array Name
  scopes : Array (Name × Name)
  classes : Array Name
  provStates : Array Name
  provScopes : Array (Name × Name)
  provClasses : Array Name
  /-- The imported modules whose header the compile read (`readHeaders`): their imports must not change. -/
  headers : Array Name
  /-- The modules that declare the declarations this module gives a non-local attribute, and whether one of them is a
  toolchain module's (`attributesOf`). -/
  provAttributes : Array Name
  provAttributesToolchain : Bool
  deriving Inhabited

/-- A read set of the read-sets file whose `names` table is `names`: each name-valued field holds indices into it. -/
def ReadSet.ofJson (names : Array Name) (j : Json) : Except String (Name × ReadSet) := do
  let name ← nameOfJson (← field j "name")
  let provides ← field j "provides"
  -- `[]` is the root namespace, a name only in the namespace position of a scope (`INTERFACE.md`, Revision 9)
  let nm (rootOk : Bool) (i : Json) : Except String Name := do
    let .ok k := i.getNat? | throw s!"its read set holds {i.compress} where it takes an index into the file's names"
    match names[k]? with
    | some m =>
      if m.isAnonymous && !rootOk then
        throw s!"its read set names the root namespace [] where it takes a module, an extension or a class"
      pure m
    | none => throw s!"its read set holds the index {k}, which is not in the file's names ({names.size})"
  let ids (o : Json) (k : String) : Except String (Array Name) := do
    let .ok a := (← field o k).getArr? | throw s!"its read set's `{k}` is not an array"
    a.mapM (nm false)
  let pairs (o : Json) (k : String) : Except String (Array (Name × Name)) := do
    let .ok a := (← field o k).getArr? | throw s!"its read set's `{k}` is not an array"
    a.mapM fun p => do
      let .ok #[a, b] := p.getArr? | throw s!"its read set holds {p.compress} where it takes a pair of indices"
      return (← nm false a, ← nm true b)
  let bool (k : String) : Except String Bool := do
    let .ok b := (← field j k).getBool? | throw s!"its read set's `{k}` is not a boolean"
    return b
  for k in ["usageDigest", "resolvedDigest", "moduleDigest"] do
    unless ((← field j k).getStr?).isOk do throw s!"its read set's `{k}` is not a string"
  let incomplete ← match j.getObjValD "incomplete" with
    | .null => pure ""
    | .str s => pure s
    | v => throw s!"its read set's `incomplete` is {v.compress}, not a string or null"
  let keep ← match j.getObjValD "verdict" with
    | .null => pure false
    | .str "keep" => pure true
    | v => throw s!"its read set's `verdict` is {v.compress}, not \"keep\" or null"
  let .ok attributesToolchain := (← field provides "attributesToolchain").getBool?
    | throw "its read set's `attributesToolchain` is not a boolean"
  return (name, {
    complete := ← bool "complete"
    incomplete
    imports := ← ids j "imports"
    closure := ← ids j "closure"
    keep
    reads := ← ids j "reads"
    readAll := ← bool "readAll"
    states := ← ids j "states"
    scopes := ← pairs j "scopes"
    classes := ← ids j "classes"
    provStates := ← ids provides "states"
    provScopes := ← pairs provides "scopes"
    provClasses := ← ids provides "classes"
    headers := ← ids j "headers"
    provAttributes := ← ids provides "attributes"
    provAttributesToolchain := attributesToolchain
  })

/-- The `lib/lean` directory of the toolchain this Lake runs under. -/
def toolchainLibDir? : BaseIO (Option FilePath) := do
  if let some home ← findLakeLeanJointHome? then return some (home / "lib" / "lean")
  return (← findLeanInstall?).map (·.leanLibDir)

/-- `isModule` and the imports of the toolchain module `m`, from its `.olean` in `lib`, or `none` if it has none. -/
def toolchainHeader? (lib : FilePath) (m : Name) : IO (Option (Bool × Array Imp)) := do
  let p := modToFilePath lib m "olean"
  unless ← p.pathExists do return none
  let (d, _) ← readModuleData p
  return some (d.isModule, d.imports.map fun i =>
    { module := i.module, all := i.importAll, isPublic := i.isExported, isMeta := i.isMeta })

/-- A row of the report. -/
structure ReportRow where
  name : Name
  status : String
  /-- The plain removals: each keeps the discovery order of every module that stays (`INTERFACE.md`, the rule). -/
  remove : Array Name := #[]
  /-- The replacement, on top of the plain removals: the imports it drops, and each import it adds with the dropped
  imports through which the module reached it. -/
  replace : Option (Array Name × Array (Name × Array Name)) := none
  /-- Each kept import, the module it carries, why, and the module that reads it through the import (for `consumer`)
  or whose discovery order dropping it would change (for `order`). -/
  keep : Array (Name × Name × String × Option Name) := #[]
  /-- Each import the manifest pins, with its reason. -/
  pinned : Array (Name × String) := #[]
  /-- Why the module's record may miss a read, if it may: the module then counts as reading its whole closure. -/
  incomplete : Option String := none
  /-- Why none of the module's imports may change, if none may: its header is read, or a record of its closure is
  incomplete. -/
  unchanged : Option String := none
  deriving Inhabited

def ReportRow.toJson (r : ReportRow) : Json :=
  Json.mkObj [
    ("name", nameJson r.name), ("status", .str r.status),
    ("remove", namesJson r.remove),
    ("replace", match r.replace with
      | none => .null
      | some (dropped, adds) => Json.mkObj [("remove", namesJson dropped),
          ("add", .arr <| adds.map fun (a, rs) => Json.mkObj [("import", nameJson a), ("replaces", namesJson rs)])]),
    ("keep", .arr <| r.keep.map fun (i, c, why, consumer?) => Json.mkObj [
      ("import", nameJson i), ("carries", nameJson c), ("why", .str why),
      ("consumer", consumer?.elim .null nameJson)]),
    ("pinned", .arr <| r.pinned.map fun (i, reason) => Json.mkObj [("import", nameJson i), ("reason", .str reason)]),
    ("incomplete", r.incomplete.elim .null .str),
    ("unchanged", r.unchanged.elim .null .str)]

/-- The order in which Lean discovers the modules that the imports `roots` reach when each module's imports are
`importsOf`, as module indices below `n`: the order of the environment's modules after a legacy file's imports. A
legacy file imports at the private level, which visits every import of every module whatever its flags, each module
after its own imports, which it visits in header order, and each module once, the first time it is reached
(`importModulesCore`'s `go`, src/Lean/Environment.lean:3202-3254). The Lake test `usageImports` checks it against
`Lean.importModules` (`discovery.lean`). -/
public def discoveryOrder (n : Nat) (importsOf : Nat → Array Nat) (roots : Array Nat) : Array Nat := Id.run do
  let mut seen := Bits.zeros n
  let mut out : Array Nat := #[]
  -- Each frame is a module being visited and the position of its next import
  let mut stack : Array (Nat × Nat) := #[]
  for r in roots do
    if seen.get r then continue
    seen := seen.set r
    stack := stack.push (r, 0)
    while !stack.isEmpty do
      let (m, k) := stack.back!
      let imps := importsOf m
      if k < imps.size then
        stack := stack.set! (stack.size - 1) (m, k + 1)
        let d := imps[k]!
        unless seen.get d do
          seen := seen.set d
          stack := stack.push (d, 0)
      else
        stack := stack.pop
        out := out.push m
  return out

/-- The reach of each prefix of the imports `xs` in the graph of strict closures `cl`, each import reaching itself:
`out[j]` is what `xs[0:j]` reach. -/
def prefixReach (n : Nat) (cl : Array Bits) (xs : Array Nat) : Array Bits := Id.run do
  let mut out := #[Bits.zeros n]
  for x in xs do out := out.push ((out.back!.union cl[x]!).set x)
  return out

/-- The reach of each suffix of the imports `xs` in the graph of strict closures `cl`, each import reaching itself:
`out[j]` is what `xs[j:]` reach. -/
def suffixReach (n : Nat) (cl : Array Bits) (xs : Array Nat) : Array Bits := Id.run do
  let mut out := Array.replicate (xs.size + 1) (Bits.zeros n)
  let mut j := xs.size
  while j > 0 do
    j := j - 1
    out := out.set! j ((out[j + 1]!.union cl[xs[j]!]!).set xs[j]!)
  return out

/-- Carries `req`, what module `i` must reach, through its final imports `final` (`INTERFACE.md`, the rule, step 4):
each member that is not one of them is added to the `props` of an import that reaches it in the graph of strict closures
`cl`, one whose reach cannot change (`mutable` false) first, and `origins` records the reader each member is carried for
(`i`, when `recI`, what `i` read, holds the member). Returns the new `props` and `origins`, and the members that no
import reaches. -/
def carryNeeds (n i : Nat) (req recI : Bits) (final : Array Nat) (mutable : Array Bool) (cl : Array Bits)
    (toolchain : Array Bool) (props : Array (Option Bits)) (origins : Array (Std.HashMap Nat Nat)) :
    Array (Option Bits) × Array (Std.HashMap Nat Nat) × Array Nat := Id.run do
  let mut props := props
  let mut origins := origins
  -- Each member but the final imports goes to the first carrier, in that order, that reaches it: one pass per carrier
  -- over the members left, not one search of the carriers per member (a module with thousands of imports)
  let mut left := req.diff (final.foldl (·.set ·) (Bits.zeros n))
  for a in final.filter (!mutable[·]!) ++ final.filter (mutable[·]!) do
    if left.isEmpty then break
    let got := left.inter cl[a]!
    if got.isEmpty then continue
    left := left.diff got
    if mutable[a]! then
      props := props.modify a fun p? => some ((p?.getD (Bits.zeros n)).union got)
      for m in got.toArrayDesc do
        unless toolchain[m]! || origins[a]!.contains m do
          let o := if recI.get m then i else (origins[i]![m]?).getD i
          origins := origins.modify a (·.insert m o)
  return (props, origins, left.toArrayDesc)

/-- What `/proc/<pid>/status` (Linux) gives of a process: its name, and its resident set and peak resident set in
bytes; `none` where there is no such file (another system, or the process ended). -/
structure ProcMem where
  name : String
  rss : Nat
  peak : Nat

def procMem (pid : Nat) : IO (Option ProcMem) := do
  let text ← try IO.FS.readFile ⟨s!"/proc/{pid}/status"⟩ catch _ => return none
  let mut m : ProcMem := { name := "", rss := 0, peak := 0 }
  for l in text.splitOn "\n" do
    match l.splitOn ":" with
    | k :: rest =>
      let v := (":".intercalate rest).trimAscii.copy
      let bytes := (((v.splitOn " ").headD "").toNat?.getD 0) * 1024
      if k == "Name" then m := { m with name := v }
      else if k == "VmRSS" then m := { m with rss := bytes }
      else if k == "VmHWM" then m := { m with peak := bytes }
    | [] => pure ()
  return some m

/-- A long analysis's progress lines on the standard error: a line as each stage begins, and every `seconds` (a
dedicated thread) the stage, how far it is when it counts, and the memory, so that a run of hours shows where it is.
`INTERFACE.md`, section `analyze`, Progress, gives the lines. -/
structure AnalyzeProgress where
  t0 : Nat
  /-- The stage, how far it is, and how much it has to do. -/
  state : IO.Ref (String × Nat × Nat)
  running : IO.Ref Bool

namespace AnalyzeProgress

def line (p : AnalyzeProgress) (msg : String) : IO Unit := do
  let err ← IO.getStderr
  err.putStrLn s!"usage-imports analyze: {msg} at {(← IO.monoMsNow) - p.t0} ms"
  err.flush

def stage (p : AnalyzeProgress) (name : String) (total : Nat := 0) : IO Unit := do
  p.state.set (name, 0, total)
  p.line (if total == 0 then s!"stage {name}" else s!"stage {name} ({total} to do)")

/-- How far the current stage is: `k` of its total. -/
@[inline] def step (p : AnalyzeProgress) (k : Nat) : IO Unit :=
  p.state.modify fun (s, _, t) => (s, k, t)

def start (seconds : Nat := 60) : IO AnalyzeProgress := do
  let p : AnalyzeProgress := { t0 := ← IO.monoMsNow, state := ← IO.mkRef ("start", 0, 0), running := ← IO.mkRef true }
  discard <| IO.asTask (prio := .dedicated) do
    repeat
      for _ in [0:seconds] do
        IO.sleep 1000
        unless ← p.running.get do return
      let (s, k, t) ← p.state.get
      let mem := match ← procMem (← IO.Process.getPID).toNat with
        | some m => s!"; rss {m.rss} bytes, peak {m.peak} bytes"
        | none => ""
      p.line s!"in {s}: {if t == 0 then "running" else s!"{k} of {t}"}{mem}"
  return p

def stop (p : AnalyzeProgress) : IO Unit := p.running.set false

end AnalyzeProgress

/-- How the removals of a module are judged against what its imports still reach. `joint` judges the set of all its
removals together, the rule; `alone` judges each removal against the module's other original imports (only the
removal control of the usageImports test uses it, to show that the test sees the difference). -/
inductive Judge | joint | alone

/-- The result of an analysis: the rows of the analyzed modules, and the problems that make it invalid. -/
structure Analysis where
  rows : Array ReportRow := #[]
  problems : Array Problem := #[]

/-- The analysis of the manifest `mj` against the read sets `sets` (`INTERFACE.md`, section The rule). -/
def analyze (mj : Json) (manifest : FilePath) (sets : Array (FilePath × Json)) (judge := Judge.joint)
    (prog? : Option AnalyzeProgress := none) : IO Analysis := do
  let stage (name : String) (total : Nat := 0) : IO Unit := do if let some p := prog? then p.stage name total
  let step (k : Nat) : IO Unit := do if let some p := prog? then if k % 256 == 0 then p.step k
  let entries ← IO.ofExcept <| modulesOf "manifest" manifest mj
  stage "manifest"
  let mut problems : Array Problem := #[]
  -- The nodes: the manifest's entries, then the toolchain modules they reach, from the sysroot
  let mut nodes : Array Node := #[]
  let mut index : Std.HashMap Name Nat := {}
  for e in entries, k in [0:entries.size] do
    let name? := (field e "name").bind nameOfJson
    if let .error err := name? then
      problems := problems.push { module? := none, reason := s!"manifest entry {k}: {err}" }
      continue
    let .ok name := name? | continue
    if index.contains name then
      problems := problems.push (.of name "the manifest lists it twice")
      continue
    match Node.ofJson name k e with
    | .ok node =>
      index := index.insert name nodes.size
      nodes := nodes.push node
    | .error err => problems := problems.push (.of name err)
  stage "toolchain headers"
  let lib? ← toolchainLibDir?
  let headerOf (m : Name) : IO (Except String (Bool × Array Imp)) := do
    let some lib := lib? | return .error "this Lake has no toolchain sysroot to read it from"
    match ← toolchainHeader? lib m with
    | some h => return .ok h
    | none => return .error s!"the toolchain at {lib} has no .olean of it"
  let mut next := 0
  let mut headed : Std.HashSet Nat := {}
  while next < nodes.size do
    let i := next
    next := next + 1
    if nodes[i]!.toolchain && !headed.contains i then
      headed := headed.insert i
      match ← headerOf nodes[i]!.name with
      | .ok (isModule, imports) => nodes := nodes.modify i fun nd => { nd with isModule, imports }
      | .error e =>
        problems := problems.push (.of nodes[i]!.name s!"it is a toolchain module, and {e}")
        continue
    for imp in nodes[i]!.imports do
      unless index.contains imp.module do
        match ← headerOf imp.module with
        | .ok (isModule, imports) =>
          headed := headed.insert nodes.size
          index := index.insert imp.module nodes.size
          nodes := nodes.push
            { name := imp.module, toolchain := true, isModule, analyze := false, imports, entry? := none }
        | .error e =>
          problems := problems.push
            (.of nodes[i]!.name s!"it imports {imp.module}, which is not in the manifest, and {e}")
  unless problems.isEmpty do return { problems }
  let n := nodes.size
  stage "closures" n
  -- Each node's imports, as node indices, each once, in header order
  let deps0 : Array (Array Nat) := nodes.map fun nd => Id.run do
    let mut out := #[]
    for imp in nd.imports do
      let d := index[imp.module]!
      unless out.contains d do out := out.push d
    return out
  -- Topological order, imports first; an import cycle is bad evidence
  let mut state := Array.replicate n 0
  let mut order : Array Nat := #[]
  for s in [0:n] do
    if state[s]! != 0 then continue
    state := state.set! s 1
    let mut stack : Array (Nat × Nat) := #[(s, 0)]
    while !stack.isEmpty do
      let (v, k) := stack.back!
      if k < deps0[v]!.size then
        stack := stack.pop.push (v, k + 1)
        let w := deps0[v]![k]!
        if state[w]! == 0 then
          state := state.set! w 1
          stack := stack.push (w, 0)
        else if state[w]! == 1 then
          return { problems := #[.of nodes[v]!.name s!"its import of {nodes[w]!.name} closes an import cycle"] }
      else
        stack := stack.pop
        state := state.set! v 2
        order := order.push v
  let mut pos := Array.replicate n 0
  for o in order, k in [0:n] do pos := pos.set! o k
  nodes := order.map (nodes[·]!)
  let deps := order.map fun o => deps0[o]!.map (pos[·]!)
  index := nodes.foldl (init := {}) fun m nd => m.insert nd.name m.size
  -- The strict closure of each node: what its imports reach
  let mut clo : Array Bits := #[]
  for i in [0:n] do
    step i
    let mut c := Bits.zeros n
    for d in deps[i]! do c := (c.union clo[d]!).set d
    clo := clo.push c
  let isLegacy (i : Nat) := !nodes[i]!.toolchain && !nodes[i]!.isModule
  let analyzed (i : Nat) := nodes[i]!.analyze && isLegacy i
  let mut tcBits := Bits.zeros n
  let mut analyzedBits := Bits.zeros n
  for i in [0:n] do
    if nodes[i]!.toolchain then tcBits := tcBits.set i
    if analyzed i then analyzedBits := analyzedBits.set i
  -- A node whose reach can change: an analyzed module, or one whose closure holds one
  let mutable : Array Bool := (Array.range n).map fun i => analyzed i || clo[i]!.meets analyzedBits
  -- The read sets
  stage "read sets"
  let mut readSets : Array (Option ReadSet) := Array.replicate n none
  for (path, j) in sets do
    let rows ← IO.ofExcept <| modulesOf "read-sets file" path j
    let file (reason : String) : Problem := { module? := none, reason := s!"{path}: {reason}" }
    let names? := (j.getObjValD "names").getArr? >>= (·.mapM (nameOfJson (anonymous := true)))
    if let .error e := names? then
      problems := problems.push (file s!"its `names` is not an array of names: {e}")
      continue
    let .ok names := names? | continue
    let errs? := (j.getObjValD "errors").getArr?
    if let .error _ := errs? then
      problems := problems.push (file "its `errors` is not an array")
      continue
    let .ok errs := errs? | continue
    for e in errs do
      match (e.getObjValD "module"), (e.getObjValD "reason").getStr? with
      | .null, .ok reason => problems := problems.push (file reason)
      | m, .ok reason => match nameOfJson m with
        | .ok m => problems := problems.push (.of m s!"{path}: {reason}")
        | .error err => problems := problems.push (file s!"an error row's `module` is not a name ({err}): {reason}")
      | _, .error _ => problems := problems.push (file s!"an error row is not a module and a reason: {e.compress}")
    for r in rows do
      let name? := (field r "name").bind nameOfJson
      if let .error err := name? then
        problems := problems.push (file s!"a read set's `name` is not a name: {err}")
        continue
      let .ok name := name? | continue
      let decoded := ReadSet.ofJson names r
      if let .error e := decoded then
        problems := problems.push (.of name s!"{path}: {e}")
        continue
      let .ok (_, rs) := decoded | continue
      -- A read set of a module outside the manifest's graph, or of a toolchain module, is no evidence of it
      if !index.contains name then
        problems := problems.push (.of name s!"{path}: the manifest has no module of that name")
        continue
      let some i := index[name]? | continue
      if nodes[i]!.toolchain then
        problems := problems.push (.of name s!"{path}: it is a toolchain module, which has no read set")
        continue
      if readSets[i]!.isSome then
        problems := problems.push { module? := some name, reason := "two read sets name it" }
      readSets := readSets.set! i (some rs)
  -- Rows of analyzed module-system files: unsupported
  let mut unsupported : Array Problem := #[]
  stage "record checks" n
  for i in [0:n] do
    step i
    let nd := nodes[i]!
    if nd.analyze && nd.isModule && !nd.toolchain then
      unsupported := unsupported.push
        (.of nd.name "it is a module-system file: lake usage-imports proposes edits for legacy files only")
    if nd.toolchain then continue
    match readSets[i]! with
    | none => problems := problems.push (.of nd.name "no read set")
    | some rs =>
      if !isLegacy i then continue
      let names := nd.imports.map (·.module)
      for m in rs.imports do
        unless names.contains m do
          problems := problems.push
            (.of nd.name s!"its record's direct import {m} is not among the manifest's imports of it")
      -- The modules with digests in its closure now, by name, against the recorded closure (`digested`): equal, or a
      -- subset where a keep verdict certified the earlier records for this build. A count is no evidence of a subset.
      let current := (clo[i]!.toArrayDesc.filter (!nodes[·]!.toolchain)).map (nodes[·]!.name)
      let recorded : Std.HashSet Name := rs.closure.foldl (·.insert ·) {}
      match current.find? (!recorded.contains ·) with
      | some m =>
        problems := problems.push (.of nd.name s!"its current closure holds {m}, which its recorded closure does \
          not: the record was made against another header graph")
      | none =>
        unless rs.keep do
          let now : Std.HashSet Name := current.foldl (·.insert ·) {}
          if let some m := rs.closure.find? (!now.contains ·) then
            problems := problems.push (.of nd.name s!"its recorded closure holds {m}, which its current closure does \
              not, and no keep verdict certifies its records for this build: the record was made against another \
              header graph")
      for m in rs.reads do
        unless (index[m]?.map clo[i]!.get).getD false do
          problems := problems.push (.of nd.name s!"it reads {m}, which is not in its closure")
      for m in rs.headers do
        unless (index[m]?.map clo[i]!.get).getD false do
          problems := problems.push (.of nd.name s!"its record observes the header of {m}, which is not in its closure")
  unless problems.isEmpty do return { problems := problems ++ unsupported }
  -- The providers of each key
  stage "providers" n
  let mut provStates : Std.HashMap Name Bits := {}
  let mut provScopes : Std.HashMap (Name × Name) Bits := {}
  let mut provClasses : Std.HashMap Name Bits := {}
  for i in [0:n] do
    step i
    let some rs := readSets[i]! | continue
    for k in rs.provStates do provStates := provStates.insert k (((provStates[k]?).getD (Bits.zeros n)).set i)
    for k in rs.provScopes do provScopes := provScopes.insert k (((provScopes[k]?).getD (Bits.zeros n)).set i)
    for k in rs.provClasses do provClasses := provClasses.insert k (((provClasses[k]?).getD (Bits.zeros n)).set i)
  -- The modules that give non-local attributes to imported declarations, with the modules that declare them; a
  -- declaring module outside the graph counts as a toolchain module's declaration does: every reader may read it
  let mut attributeGivers : Array Nat := #[]
  let mut attributeTargets : Array (Array Nat) := Array.replicate n #[]
  let mut attributesToolchain : Array Bool := Array.replicate n false
  for i in [0:n] do
    let some rs := readSets[i]! | continue
    let targets := rs.provAttributes.filterMap (index[·]?)
    let outside := rs.provAttributes.any fun m => (index[m]?).isNone
    unless targets.isEmpty && !outside && !rs.provAttributesToolchain do
      attributeGivers := attributeGivers.push i
      attributeTargets := attributeTargets.set! i targets
      attributesToolchain := attributesToolchain.set! i (rs.provAttributesToolchain || outside)
  -- What each mutable legacy module read (`rec`), and what must stay in its reach (`need`)
  stage "needs" n
  let mut recs : Array (Option Bits) := Array.replicate n none
  let mut needs : Array (Option Bits) := Array.replicate n none
  for i in [0:n] do
    step i
    unless mutable[i]! && isLegacy i do continue
    let some rs := readSets[i]! | continue
    let c := clo[i]!
    -- A record that may miss a read counts as a read of the whole closure, and freezes it (below)
    let mut r := if rs.readAll || !rs.complete then c else Bits.zeros n
    for m in rs.reads do r := r.set index[m]!
    for k in rs.states do if let some p := provStates[k]? then r := r.unionInter p c
    for k in rs.scopes do if let some p := provScopes[k]? then r := r.unionInter p c
    for k in rs.classes do if let some p := provClasses[k]? then r := r.unionInter p c
    -- Each module that gives a non-local attribute to a declaration of a module it read, or to a toolchain module's
    -- declaration, stays in reach: a lookup of the declaration by name can read what it gives (`attributesOf`)
    for g in attributeGivers do
      if c.get g && (attributesToolchain[g]! || attributeTargets[g]!.any r.get) then r := r.set g
    recs := recs.set! i (some r)
    -- What the module exports must stay in its reach as what it read does (`INTERFACE.md`, Revision 8)
    let exported := nodes[i]!.exports.foldl (init := Bits.zeros n) fun b m => b.set index[m]!
    needs := needs.set! i (some ((r.union exported).unionInter tcBits c))
  -- Reach through the imports `xs`, in the graph whose strict closures are `cl`, and the smallest-reach set covering
  -- `req` beyond `seed` there: the members of `req` that neither another member nor `seed` reaches
  let reachIn (cl : Array Bits) (xs : Array Nat) : Bits :=
    xs.foldl (init := Bits.zeros n) fun b x => (b.union cl[x]!).set x
  let antichainIn (cl : Array Bits) (req seed : Bits) : Array Nat := Id.run do
    let mut covered := seed
    let mut out := #[]
    for r in req.toArrayDesc do
      if covered.get r then continue
      out := out.push r
      covered := (covered.union cl[r]!).set r
    return out
  stage "frozen"
  let initIdx? := index[`Init]?
  -- The analyzed modules none of whose imports may change, with why (`INTERFACE.md`, the rule, step 3): one whose header
  -- a module of the manifest read
  let mut headerReaders : Std.HashMap Nat (Array Name) := {}
  for j in [0:n] do
    let some rs := readSets[j]! | continue
    for h in rs.headers do
      if let some k := index[h]? then
        if analyzed k then headerReaders := headerReaders.insert k (((headerReaders[k]?).getD #[]).push nodes[j]!.name)
  let mut frozen : Std.HashMap Nat String := headerReaders.fold (init := {}) fun m k rs =>
    m.insert k s!"its header is read by {", ".intercalate ((rs.qsort nameLt).toList.map toString)}"
  -- A module whose record is incomplete may have observed anything: every header and every order in its closure
  -- (`INTERFACE.md`, Revision 12). So its own imports and those of every module of its closure stay as they are.
  for j in [0:n] do
    let some rs := readSets[j]! | continue
    if rs.complete || !isLegacy j then continue
    for k in (clo[j]!.set j).toArrayDesc do
      if analyzed k && !frozen.contains k then
        frozen := frozen.insert k <|
          if k == j then s!"its record is incomplete ({rs.incomplete}), so it observes everything it reaches"
          else s!"the record of {nodes[j]!.name}, which reaches it, is incomplete ({rs.incomplete})"
  -- The order in which Lean discovers the modules that the imports `roots` reach, when each module's imports are
  -- `importsOf` (`discoveryOrder`)
  let discovery (importsOf : Nat → Array Nat) (roots : Array Nat) : Array Nat := discoveryOrder n importsOf roots
  let toolchainOf : Array Bool := nodes.map (·.toolchain)
  -- Where `after` is not `before` with the modules that left deleted: the modules at the first place where the two
  -- differ (that of `before` and that of `after`, when each has one); none when every module that stays keeps its place
  let misplaced? (before after : Array Nat) : Option (Array Nat) := Id.run do
    let staying := after.foldl (·.set ·) (Bits.zeros n)
    let mut k := 0
    for m in before do
      if staying.get m then
        if after[k]? != some m then return some (#[m] ++ (after[k]?).toArray)
        k := k + 1
    return if k == after.size then none else some (after[k]?).toArray
  -- The plain removals (`INTERFACE.md`, the rule, steps 1 to 5): one pass, importers first, made again after each round
  -- of the order check pins more imports. `edgePins` holds, per module, each import the order check pinned and the
  -- module whose order dropping it changed; `beforeOrders` each module's discovery order in the original graph.
  let mut edgePins : Std.HashMap Nat (Array (Nat × Nat)) := {}
  let mut beforeOrders : Std.HashMap Nat (Array Nat) := {}
  let mut props : Array (Option Bits) := Array.replicate n none
  let mut origins : Array (Std.HashMap Nat Nat) := Array.replicate n {}
  let mut finals : Array (Array Nat) := deps
  let mut rows : Std.HashMap Nat ReportRow := {}
  let mut internal : Array Problem := #[]
  -- A module's final imports are a function of its `props` and its order pins alone (its need, its imports, its
  -- manifest pins and the graph do not change between rounds): a module whose two are the last round's keeps that
  -- round's finals, and its removal loop, a discovery walk per candidate, is skipped. `USAGE_IMPORTS_TEST_NO_MEMO`,
  -- for tests only, turns this off, so that a test can compare the reports
  let memoOn := (← IO.getEnv "USAGE_IMPORTS_TEST_NO_MEMO").isNone
  let mut memo : Array (Option (Option Bits × Array (Nat × Nat) × Array Nat)) := Array.replicate n none
  let sameProps (a b : Option Bits) : Bool := match a, b with
    | none, none => true
    | some x, some y => x.equal y
    | _, _ => false
  let mut round := 0
  repeat
    round := round + 1
    stage s!"round {round}: removals" n
    props := Array.replicate n none
    origins := Array.replicate n {}
    finals := deps
    rows := {}
    internal := #[]
    let mut i := n
    while i > 0 do
      i := i - 1
      step (n - i)
      let some need := needs[i]! | continue
      let req := match props[i]! with
        | some p => need.union p
        | none => need
      let imps := deps[i]!
      let mut final := imps
      if analyzed i then
        let frozenWhy? := frozen[i]?
        let pinnedIdx := nodes[i]!.pins.map (index[·.1]!)
        let orderPins := (edgePins[i]?).getD #[]
        let memoHit? : Option (Array Nat) := if !memoOn || frozenWhy?.isSome then none else
          match memo[i]! with
          | some (p, ps, f) => if sameProps p props[i]! && ps == orderPins then some f else none
          | none => none
        if let some f := memoHit? then
          final := f
        else if frozenWhy?.isNone then
          let fixed := imps.filter fun x => some x == initIdx? || pinnedIdx.contains x || orderPins.any (·.1 == x)
          -- Each other import, from the last to the first, against the imports still kept (against all the original
          -- ones for the removal control): dropped when the rest still reaches `req` and keeps `i`'s discovery order.
          -- What the rest reaches is what the imports before `x` reach (`pre`) and what those after it that stay reach
          -- (`keptAfter`; all those after it, `suf`, for the removal control): one union per candidate, not one per
          -- candidate and import (a module with thousands of imports)
          let pre := prefixReach n clo imps
          let suf := match judge with
            | .joint => #[]
            | .alone => suffixReach n clo imps
          let mut keptAfter := Bits.zeros n
          let mut current? : Option (Array Nat) := none
          let mut j := imps.size
          while j > 0 do
            j := j - 1
            let x := imps[j]!
            if fixed.contains x then
              keptAfter := (keptAfter.union clo[x]!).set x
              continue
            let rest := match judge with
              | .joint => pre[j]!.union keptAfter
              | .alone => pre[j]!.union suf[j + 1]!
            unless (req.diff rest).isEmpty do
              keptAfter := (keptAfter.union clo[x]!).set x
              continue
            -- Lean skips a header import that the imports before it already reached, so dropping such an import
            -- leaves the discovery order as it is: no order to compute
            if pre[j]!.get x then
              final := final.filter (· != x)
              continue
            let base := match judge with
              | .joint => final
              | .alone => imps
            let cand := base.filter (· != x)
            if !beforeOrders.contains i then
              beforeOrders := beforeOrders.insert i (discovery (deps[·]!) deps[i]!)
            let original := beforeOrders[i]!
            let before := match judge with
              | .joint => current?.getD original
              | .alone => original
            let after := discovery (deps[·]!) cand
            if (misplaced? before after).isSome then
              keptAfter := (keptAfter.union clo[x]!).set x
              continue
            final := final.filter (· != x)
            current? := some after
          if memoOn then memo := memo.set! i (some (props[i]!, orderPins, final))
        let remove := imps.filter (!final.contains ·)
        let recI := recs[i]!.getD (Bits.zeros n)
        let incomplete? := readSets[i]!.bind fun rs => if rs.complete then none else some rs.incomplete
        let whyOf (r : Nat) : String × Option Name :=
          if recI.get r then ("read", none)
          else if nodes[i]!.exports.contains nodes[r]!.name then ("exported", none)
          else if (props[i]!.map (·.get r)).getD false then
            ("consumer", some nodes[(origins[i]![r]?).getD i]!.name)
          else ("unrecorded", none)
        -- What the final imports but one reach: the reach of those before it and of those after it
        let (preF, sufF) := if frozenWhy?.isSome then (#[], #[]) else (prefixReach n clo final, suffixReach n clo final)
        let keptIdx := (Array.range final.size).filter fun j =>
          some final[j]! != initIdx? && !pinnedIdx.contains final[j]!
        let keep : Array (Name × Name × String × Option Name) := keptIdx.map fun j =>
          let a := final[j]!
          let nm := nodes[a]!.name
          if frozenWhy?.isSome then (nm, nm, "unchanged", none)
          else if let some (_, c) := orderPins.find? (·.1 == a) then (nm, nm, "order", some nodes[c]!.name)
          else
            -- The member of `req` that only `a` reaches among the final imports, `a` itself first; none when `a`
            -- stays for `i`'s own discovery order
            let lost := req.diff (preF[j]!.union sufF[j + 1]!)
            match (if lost.get a then some a else lost.toArrayDesc.find? (clo[a]!.get ·)) with
            | some r =>
              let (why, consumer?) := whyOf r
              (nm, nodes[r]!.name, why, consumer?)
            | none => (nm, nm, "order", some nodes[i]!.name)
        rows := rows.insert i {
          name := nodes[i]!.name
          status := if remove.isEmpty then "clean" else "findings"
          remove := remove.map (nodes[·]!.name)
          keep
          pinned := nodes[i]!.pins
          incomplete := incomplete?
          unchanged := frozenWhy? }
      finals := finals.set! i final
      -- Each member of `req` that is not an import is reached through one; a mutable carrier must keep it
      let (p, o, lost) :=
        carryNeeds n i req (recs[i]!.getD (Bits.zeros n)) final mutable clo toolchainOf props origins
      props := p
      origins := o
      for r in lost do
        internal := internal.push
          (.of nodes[i]!.name s!"internal: no proposed import of it reaches {nodes[r]!.name}, which it needs")
    -- The order check: each legacy module that the plan changes, or whose closure holds one, keeps the discovery order
    -- of every module it still reaches. A dropped import that is, or reaches, one of the first two modules out of place
    -- is pinned, and the plan made again; each round pins at least one more import, so the rounds end. Each pin is
    -- applied at once to the finals that the checks read (`cur`: the import back in its place, as the next round's
    -- plan keeps it), and the module's order is checked again: one round pins the culprits of every misplacement of
    -- an order, one after another, not only of the first. The next round makes the plan again with all of them and
    -- checks every order
    let changed : Array Bool := (Array.range n).map fun j => finals[j]!.size != deps[j]!.size
    unless changed.any id do break
    stage s!"round {round}: order check" n
    let changedBits := (Array.range n).foldl (init := Bits.zeros n) fun b j => if changed[j]! then b.set j else b
    let mut pinCount := 0
    let mut cur := finals
    for j in [0:n] do
      step j
      unless isLegacy j && (changed[j]! || clo[j]!.meets changedBits) do continue
      if !beforeOrders.contains j then
        beforeOrders := beforeOrders.insert j (discovery (deps[·]!) deps[j]!)
      let before := beforeOrders[j]!
      let inClosure := (clo[j]!.set j).toArrayDesc.filter (changed[·]!)
      -- The imports dropped in the closure's changed modules that are still out of `cur`, listed at the first
      -- misplacement; each pass pins, and puts back, at least one of them, so the passes end
      let mut pending? : Option (Array (Nat × Nat)) := none
      repeat
        let after := discovery (cur[·]!) cur[j]!
        let some moved := misplaced? before after | break
        let pending : Array (Nat × Nat) := match pending? with
          | some o => o
          | none => inClosure.foldl (init := #[]) fun acc k =>
            let kept : Std.HashSet Nat := cur[k]!.foldl (·.insert ·) {}
            (deps[k]!.filter (!kept.contains ·)).foldl (fun acc x => acc.push (k, x)) acc
        let mut culprits := pending.filter fun (_, x) => moved.any fun p => x == p || clo[x]!.get p
        if culprits.isEmpty then culprits := pending
        if culprits.isEmpty then break
        let back : Std.HashSet (Nat × Nat) := culprits.foldl (·.insert ·) {}
        pending? := some (pending.filter (!back.contains ·))
        let mut touched : Std.HashMap Nat (Array Nat) := {}
        for (k, x) in culprits do
          let ps := (edgePins[k]?).getD #[]
          unless ps.any (·.1 == x) do
            edgePins := edgePins.insert k (ps.push (x, j))
            pinCount := pinCount + 1
          touched := touched.insert k (((touched[k]?).getD #[]).push x)
        -- Each such module's imports in header order, those pinned back in their places
        for (k, xs) in touched do
          let keep : Std.HashSet Nat := xs.foldl (·.insert ·) (cur[k]!.foldl (·.insert ·) {})
          cur := cur.set! k (deps[k]!.filter keep.contains)
    if let some p := prog? then p.line s!"round {round}: the order check pinned {pinCount} imports"
    if pinCount == 0 then break
  -- Every need again, in the graph of the plain removals, whose strict closures are `clo1`
  stage "closures after the removals" n
  let mut clo1 : Array Bits := #[]
  for j in [0:n] do
    step j
    if mutable[j]! then
      let mut c := Bits.zeros n
      for d in finals[j]! do c := (c.union clo1[d]!).set d
      clo1 := clo1.push c
    else
      clo1 := clo1.push clo[j]!
  for j in [0:n] do
    let some need := needs[j]! | continue
    if let some r := (need.diff clo1[j]!).toArrayDesc[0]? then
      internal := internal.push
        (.of nodes[j]!.name s!"internal: the proposed removals lose {nodes[r]!.name}, which it needs")
  unless internal.isEmpty do return { problems := internal ++ unsupported }
  -- The replacements (`INTERFACE.md`, the rule): the same visit over the graph of the plain removals, each analyzed
  -- module taking the smallest-reach set covering what it must reach where that shrinks its closure, with no order check
  let plain := finals
  let mutable1 : Array Bool := (Array.range n).map fun j => analyzed j || clo1[j]!.meets analyzedBits
  let mut props2 : Array (Option Bits) := Array.replicate n none
  let mut finals2 : Array (Array Nat) := plain
  stage "replacements" n
  let mut i := n
  while i > 0 do
    i := i - 1
    step (n - i)
    let some need := needs[i]! | continue
    let req := match props2[i]! with
      | some p => need.union p
      | none => need
    let cur := plain[i]!
    let mut final := cur
    if analyzed i && !frozen.contains i then
      let pinnedIdx := nodes[i]!.pins.map (index[·.1]!)
      let mut fixed := cur.filter fun x => some x == initIdx? || pinnedIdx.contains x
      let mut target := antichainIn clo1 req (reachIn clo1 fixed)
      if let some init := initIdx? then
        if target.contains init && !cur.contains init then
          fixed := fixed ++ cur.filter fun x => !fixed.contains x && clo1[x]!.get init
          target := antichainIn clo1 req (reachIn clo1 fixed)
      let kept := cur.filter fun x => fixed.contains x || target.contains x
      let adds := (target.filter (!cur.contains ·)).qsort fun x y => nameLt nodes[x]!.name nodes[y]!.name
      let reachCur := reachIn clo1 cur
      let reachNew := reachIn clo1 (kept ++ adds)
      if (reachNew.diff reachCur).isEmpty && !reachNew.equal reachCur then
        final := kept ++ adds
        let dropped := cur.filter (!kept.contains ·)
        rows := rows.modify i fun r => { r with
          status := "findings"
          replace := some (dropped.map (nodes[·]!.name),
            adds.map fun a => (nodes[a]!.name, (dropped.filter (clo1[·]!.get a)).map (nodes[·]!.name))) }
    finals2 := finals2.set! i final
    -- As in the plain plan, from the final imports of this one, carriers chosen by their closure in the plain graph
    let (p, _, lost) := carryNeeds n i req (Bits.zeros n) final mutable1 clo1 toolchainOf props2 origins
    props2 := p
    for r in lost do
      internal := internal.push
        (.of nodes[i]!.name s!"internal: no replacement import of it reaches {nodes[r]!.name}, which it needs")
  -- Every need again, in the graph of the replacements
  stage "closures after the replacements" n
  let mut clo2 : Array Bits := #[]
  for j in [0:n] do
    step j
    if mutable1[j]! then
      let mut c := Bits.zeros n
      for d in finals2[j]! do c := (c.union clo2[d]!).set d
      clo2 := clo2.push c
    else
      clo2 := clo2.push clo1[j]!
  for j in [0:n] do
    let some need := needs[j]! | continue
    if let some r := (need.diff clo2[j]!).toArrayDesc[0]? then
      internal := internal.push
        (.of nodes[j]!.name s!"internal: the proposed replacements lose {nodes[r]!.name}, which it needs")
  unless internal.isEmpty do return { problems := internal ++ unsupported }
  -- The rows, in manifest order
  stage "rows"
  let analyzedEntries := (Array.range n).filter (fun j => nodes[j]!.analyze && !nodes[j]!.toolchain)
    |>.qsort fun a b => nodes[a]!.entry?.getD 0 < nodes[b]!.entry?.getD 0
  let out : Array ReportRow := analyzedEntries.map fun j =>
    if nodes[j]!.isModule then { name := nodes[j]!.name, status := "unsupported" }
    else rows[j]?.getD { name := nodes[j]!.name, status := "clean" }
  return { rows := out, problems := unsupported }

/-- `lake usage-imports analyze`: exit 0 clean, 1 findings (0 with `reportOnly`), 2 invalid. -/
def runAnalyze (manifest : FilePath) (readsets : Array FilePath) (out? : Option FilePath) (reportOnly : Bool)
    (judge := Judge.joint) : IO UInt32 := do
  let prog ← AnalyzeProgress.start
  let (mj, a) ← tryFinally (do
      prog.stage "read the inputs"
      let mj ← readJsonFile "manifest" manifest
      let sets ← readsets.mapM fun p => do return (p, ← readJsonFile "read-sets file" p)
      let a ← analyze mj manifest sets judge prog
      prog.stage "done"
      pure (mj, a)) prog.stop
  let status :=
    if !a.problems.isEmpty then "invalid"
    else if a.rows.any (·.status == "findings") then "findings"
    else "clean"
  let analyzedCount := mj.getObjValD "modules" |>.getArr?.toOption.getD #[] |>.filter (fun e =>
    (e.getObjValD "analyze").getBool?.toOption.getD false && (e.getObjValD "kind").getStr?.toOption == some "module")
    |>.size
  emit out? <| (Json.mkObj [
    ("version", toJson 1), ("status", .str status), ("analyzed", toJson analyzedCount),
    ("modules", .arr (a.rows.map (·.toJson))),
    ("errors", .arr (a.problems.map (·.toJson)))]).pretty ++ "\n"
  for p in a.problems do
    IO.eprintln s!"usage-imports analyze: {p.module?.getD .anonymous}: {p.reason}"
  -- A build that discards the report of an action that exits 1 still shows each finding
  if status == "findings" && !reportOnly then
    for r in a.rows do
      for x in r.remove do
        IO.eprintln s!"usage-imports analyze: {r.name}: remove import {x}"
      if let some (dropped, adds) := r.replace then
        for x in dropped do
          IO.eprintln s!"usage-imports analyze: {r.name}: replace: remove import {x}"
        for (x, replaces) in adds do
          IO.eprintln s!"usage-imports analyze: {r.name}: replace: add import {x} (in place of {replaces.toList})"
  return match status with
    | "invalid" => 2
    | "findings" => if reportOnly then 0 else 1
    | _ => 0

/-! ## `verify` -/

/-- A row of the report, as `verify` applies it: its plain removals, and its replacement's dropped and added imports. -/
structure Proposal where
  name : Name
  remove : Array Name
  replace : Option (Array Name × Array Name)

def Proposal.ofJson (j : Json) : Except String Proposal := do
  let name ← nameOfJson (← field j "name")
  let remove ← namesOfJson (← field j "remove")
  let replace ← match j.getObjValD "replace" with
    | .null => pure none
    | r => do
      let dropped ← namesOfJson (← field r "remove")
      let adds ← (← (← field r "add").getArr?).mapM fun a => do nameOfJson (← field a "import")
      pure (some (dropped, adds))
  return { name, remove, replace }

/-- How `verify` compares a file that a module owns, when its digest differs between two builds: `raw`, a difference;
`header`, for a module whose source the edit changed, a difference unless the two files are the same but for that
header (`sameButHeader`); `derived`, built from the module's `.c`, so for a module whose source the edit changed not
compared, as its `.c` is; `skip`, Lake's bookkeeping of the build, which follows from the files compared. -/
inductive Rule where
  | raw | header | derived | skip
  deriving BEq, Inhabited

/-- The files Lake writes for module `m`, by kind, each with the rule `verify` compares it by. The trace counts by the
compile's messages, its `log` field (`snapDigest`). -/
def moduleFiles (m : Module) : Array (String × FilePath × Rule) := #[
  ("olean", m.oleanFile, .header), ("ilean", m.ileanFile, .header), ("c", m.cFile, .header),
  ("olean.private", m.oleanPrivateFile, .raw), ("olean.server", m.oleanServerFile, .raw), ("ir", m.irFile, .raw),
  ("ir.sig", m.irSigFile, .raw), ("log", m.traceFile, .raw), ("usage", m.usageFile, .raw),
  ("resolved", m.resolvedFile, .raw), ("usekey", m.usekeyFile, .raw), ("usepack", m.usepackFile, .raw),
  ("c.o.export", m.coExportFile, .derived), ("c.o.noexport", m.coNoExportFile, .derived), ("bc", m.bcFile, .derived),
  ("bc.o", m.bcoFile, .derived), ("dynlib", m.dynlibFile, .derived),
  ("ir.trace", m.irTraceFile, .skip), ("setup.json", m.setupFile, .skip), ("irsetup.json", m.irSetupFile, .skip),
  ("ltar", m.ltarFile, .skip)]

/-- `p`'s components joined by `/`, without `.` or empty components but the leading one of an absolute path: how
`verify` writes a path that is canonical already (`canonPath`). -/
def normPath (p : FilePath) : String :=
  match p.components with
  | "" :: rest => "/" ++ "/".intercalate (rest.filter fun c => c != "" && c != ".")
  | cs => "/".intercalate (cs.filter fun c => c != "" && c != ".")

/-- The canonical form of the path `p`, which `verify` gives every path it compares, reads back or writes in its
output, and `apply` every path it writes: its real path (`IO.FS.realPath`, `realpath(3)`: absolute, every symbolic link
and `.` and `..` resolved), or, for a path that does not exist, the canonical form of its parent with its last
component added (`..` drops the parent's last component), since a component that does not exist is no link. A walk of
the workspace from its canonical root, which follows no link, names each file by this form too. `cache` keeps each
answer by the path asked. -/
partial def canonPath (cache : IO.Ref (Std.HashMap String String)) (p : FilePath) : IO String := do
  let p ← if p.isAbsolute then pure p else return ← canonPath cache ((← IO.currentDir) / p)
  if let some c := (← cache.get)[p.toString]? then return c
  let c ← match ← (IO.FS.realPath p).toBaseIO with
    | .ok r => pure (normPath r)
    | .error _ =>
      let cs := p.components
      if cs.length ≤ 2 then pure (normPath p) else
      let parent ← canonPath cache ⟨"/".intercalate cs.dropLast⟩
      let last := cs.getLast!
      if last == "" || last == "." then pure parent
      else if last == ".." then pure ((((FilePath.mk parent).parent).map (·.toString)).getD "/")
      else pure (if parent == "/" then "/" ++ last else parent ++ "/" ++ last)
  cache.modify (·.insert p.toString c)
  return c

/-- The normalized path `p` relative to the normalized directory `root`, when it is under it. -/
def relTo (root p : String) : String :=
  if root.isEmpty then p
  else if p.startsWith (root ++ "/") then (p.drop (root.length + 1)).copy
  else p

/-- Every regular file under `dir`, but in a directory whose name `skip` gives; a symbolic link is not followed. -/
partial def walkFiles (dir : FilePath) (skip : String → Bool) (acc : Array FilePath := #[]) :
    IO (Array FilePath) := do
  let mut acc := acc
  for e in ← dir.readDir do
    match (← e.path.symlinkMetadata).type with
    | .dir => unless skip e.fileName do acc ← walkFiles e.path skip acc
    | .file => acc := acc.push e.path
    | _ => pure ()
  return acc

/-- The digest a snapshot gives the file at `p`, and whether it is of a message log: of its bytes, or, for a trace Lake
writes for its own targets (`owned`, `Owners.traces`) that is JSON with a `log` field, of that field, the messages of
the build that wrote it. A trace that is not such JSON is digested by its bytes, and its digest is not of a log. -/
def snapDigest (p : FilePath) (owned := false) : IO (String × Bool) := do
  let bytes ← IO.FS.readBinFile p
  if owned then
    if let some text := String.fromUTF8? bytes then
      if let .ok j := Json.parse text then
        if let .ok log := j.getObjVal? "log" then
          return (fileDigestOf log.compress.toUTF8, true)
  return (fileDigestOf bytes, false)

/-- The SHA-256 digests, in lowercase hex, of `paths`, from one run of `sha256sum`, or `none` when it does not run or
its output is not one digest per path. A digest line of a path with a backslash or a newline starts with `\`. -/
def sha256sumBatch (paths : Array FilePath) : IO (Option (Array String)) := do
  let r ← match ← (IO.Process.output { cmd := "sha256sum", args := #["--"] ++ paths.map (·.toString) }).toBaseIO with
    | .ok r => pure r
    | .error _ => return none
  if r.exitCode != 0 then return none
  let lines := (r.stdout.splitOn "\n").filter (!·.isEmpty)
  if lines.length != paths.size then return none
  let mut out := #[]
  for l in lines do
    let l := if l.startsWith "\\" then (l.drop 1).copy else l
    let hex := (l.take 64).copy
    unless hex.length == 64 && hex.all (fun c => c.isDigit || ('a' ≤ c && c ≤ 'f')) do return none
    out := out.push hex
  return some out

/-- The digests (`fileDigestOf`) of `paths`, every file read in full by `sha256sum` processes running in parallel, one
per hardware thread up to 32, each over its share of the paths, a few hundred at a time; or `none` when `sha256sum`
does not run. Each size is the file's size when its digest is taken. -/
def sha256sumFiles (paths : Array FilePath) : IO (Option (Array String)) := do
  let k := max 1 (min (min 32 (System.Platform.Internal.getHardwareConcurrency ()).toNat) paths.size)
  let mut tasks := #[]
  for i in [0:k] do
    let share := (List.range ((paths.size + k - 1 - i) / k)).toArray.map fun j => paths[i + j * k]!
    tasks := tasks.push <| ← IO.asTask (prio := .dedicated) do
      let mut out : Array String := #[]
      for b in [0:(share.size + 255) / 256] do
        let batch := share.extract (b * 256) ((b + 1) * 256)
        let some hs ← sha256sumBatch batch | return none
        for (p, h) in batch.zip hs do
          out := out.push s!"{h}:{(← p.metadata).byteSize}"
      return some out
  let mut out := Array.replicate paths.size ""
  for i in [0:k] do
    let .ok (some ds) ← IO.wait tasks[i]! | return none
    for j in [0:ds.size] do
      out := out.set! (i + j * k) ds[j]!
  return some out

/-- Every file of a workspace but in `.git` and `.jj` directories, by its canonical path (`canonPath`: `root` must be
canonical, and the walk follows no link), with its digest: a trace of `traces` (`Owners.traces`) by its log
(`snapDigest`), every other file by its bytes, read by `sha256sumFiles`, or by `snapDigest` when `sha256sum` does not
run; and the traces whose digest is of a message log. Each snapshot reads every file again in full. -/
structure Snapshot where
  digests : Std.HashMap String String := {}
  /-- The traces whose digest is of their `log` field, the trace read as JSON (`snapDigest`): only a difference of
  such a trace in both snapshots is one of the messages alone. -/
  logs : Std.HashSet String := {}

def Snapshot.size (s : Snapshot) : Nat := s.digests.size

def Snapshot.contains (s : Snapshot) (p : String) : Bool := s.digests.contains p

def snapshotTree (root : FilePath) (traces : Std.HashSet String) : IO Snapshot := do
  let (owned, others) := (← walkFiles root (fun n => n == ".git" || n == ".jj")).partition
    (traces.contains <| normPath ·)
  let mut digests : Std.HashMap String String := {}
  let mut logs : Std.HashSet String := {}
  for p in owned do
    let (d, isLog) ← snapDigest p (owned := true)
    digests := digests.insert (normPath p) d
    if isLog then logs := logs.insert (normPath p)
  match ← sha256sumFiles others with
  | some ds => for (p, d) in others.zip ds do digests := digests.insert (normPath p) d
  | none => for p in others do digests := digests.insert (normPath p) (← snapDigest p).1
  return { digests, logs }

/-- The digest of a snapshot: of its paths, sorted, each with its digest, one per line. -/
def treeDigest (s : Snapshot) : String :=
  fileDigestOf <| ((s.digests.toArray.qsort (·.1 < ·.1)).foldl (fun acc (p, d) => acc ++ p ++ " " ++ d ++ "\n")
    "").toUTF8

/-- The files of the workspace that a module of the build graph owns, by canonical path (`canonPath`), with the module,
the kind of the file and its rule (`moduleFiles`), and each module's files by kind; the files `verify` never compares,
which hold times: each package's stamp stores (`Module.sourceStampFile`) and the workspace's module-times record
(`Lake.ModuleTimes`); and the traces Lake writes for its own targets, by path: each module's, those beside a module's
files, and those beside the root package's executables and libraries, which a snapshot reads by their logs; and each
binary of a root-package library (its static, static-export and shared library, which Lake links from its modules'
objects), with the library's modules (its globs'; `verify` adds the root package's modules they import, which Lake
links too): built from their `.c`, it and the files Lake writes beside it (`diffSnapshots`) are not compared in a
round that edits one of them, as their `.c.o` are not (`Rule.derived`). -/
structure Owners where
  files : Std.HashMap String (Name × String × Rule) := {}
  byModule : Std.HashMap Name (Array (String × String × Rule)) := {}
  skipped : Std.HashSet String := {}
  traces : Std.HashSet String := {}
  libs : Std.HashMap String (Array Name) := {}

def Owners.of (canon : FilePath → IO String) (ws : Workspace) (mods : Array Module) : IO Owners := do
  let mut files : Std.HashMap String (Name × String × Rule) := {}
  let mut byModule : Std.HashMap Name (Array (String × String × Rule)) := {}
  let mut traces : Std.HashSet String := {}
  for m in mods do
    traces := traces.insert (← canon m.traceFile)
    let mut own := #[]
    for (k, p, r) in moduleFiles m do
      let c ← canon p
      files := files.insert c (m.name, k, r)
      own := own.push (k, c, r)
      traces := traces.insert (c ++ ".trace")
    byModule := byModule.insert m.name own
  for exe in ws.root.leanExes do
    traces := traces.insert ((← canon exe.file) ++ ".trace")
  let mut libs : Std.HashMap String (Array Name) := {}
  for lib in ws.root.leanLibs do
    let names := (← lib.getModuleArray).map (·.name)
    for f in #[lib.staticLibFile, lib.staticExportLibFile, lib.sharedLibFile] do
      let c ← canon f
      traces := traces.insert (c ++ ".trace")
      libs := libs.insert c names
  let mut skipped : Std.HashSet String := {}
  for pkg in ws.packages do
    for f in #["source.stamps", "outputs.stamps"] do
      skipped := skipped.insert (← canon (pkg.buildDir / f))
  for f in #[moduleTimesFileName, ⟨legacyModuleTimesFileName⟩] do
    skipped := skipped.insert (← canon (ws.lakeDir / f))
  return { files, byModule, skipped, traces, libs }

/-- The differences between two snapshots: each module whose files differ, with the kinds of those files (`missing` for
an `.olean` of the first that the second lacks; `log` for a trace whose digest is of its message log in both snapshots,
so that only the messages differ; `trace` for a trace missing from either, or not read as JSON with a `log` in either,
whose difference is not known to be of the messages), and each other file that differs, by its path in the
workspace. -/
structure Diff where
  modules : Array (Name × Array String) := #[]
  files : Array String := #[]

def Diff.isEmpty (d : Diff) : Bool := d.modules.isEmpty && d.files.isEmpty

def Diff.json (d : Diff) : Array Json :=
  d.modules.map (fun (m, ks) => Json.mkObj [("name", nameJson m), ("outputs", .arr (ks.map .str))]) ++
    d.files.map fun p => Json.mkObj [("path", .str p)]

/-- `d`'s modules split by the outputs already seen to differ between two builds of the same sources: of each module
`may` admits, the kinds `seen` holds (the first array) and the others (the second); each other module whole in the
second. A module with no kind left on a side is not on that side. -/
def Diff.splitSeen (d : Diff) (may : Name → Bool) (seen : Name → String → Bool) :
    Array (Name × Array String) × Array (Name × Array String) :=
  d.modules.foldl (init := (#[], #[])) fun (ex, kp) (m, ks) =>
    if !may m then (ex, kp.push (m, ks)) else
      let (s, f) := ks.partition (seen m)
      (if s.isEmpty then ex else ex.push (m, s), if f.isEmpty then kp else kp.push (m, f))

/-- The modules linked into the library whose binary is the canonical path `p`, or that Lake wrote `p` beside (its
`.hash`, its link's response file `.rsp`, its `.trace`): `Owners.libs`. -/
def Owners.libOf? (o : Owners) (p : String) : Option (Array Name) :=
  o.libs.fold (init := (none : Option (Array Name))) fun acc l ms =>
    if acc.isNone && (p == l || p.startsWith (l ++ ".")) then some ms else acc

/-- The differences of snapshot `b` from snapshot `a`, over every path of either but those of `ignore`, the stamp
stores, and the hashes Lake writes beside a module's files: a module's file by its rule, where the modules of `edited`
are those whose source the edit changed, and `sameHeader m k` compares a `header` file of kind `k` of module `m`; a
library's binary, and each file Lake writes beside it (its `.hash`, its link's response file `.rsp`, its `.trace`), as
derived from its modules' `.c` (not compared when `edited` holds one of them). -/
def diffSnapshots (a b : Snapshot) (o : Owners) (root : String) (edited : Array Name)
    (ignore : Std.HashSet String) (sameHeader : Name → String → IO Bool) : IO Diff := do
  let mut paths : Array String := #[]
  for (p, _) in a.digests do paths := paths.push p
  for (p, _) in b.digests do unless a.contains p do paths := paths.push p
  let mut mods : Std.HashMap Name (Array String) := {}
  let mut order : Array Name := #[]
  let mut files : Array String := #[]
  for p in paths.qsort (· < ·) do
    if ignore.contains p || o.skipped.contains p then continue
    let da := a.digests[p]?
    let db := b.digests[p]?
    if da == db then continue
    match o.files[p]? with
    | some (m, k, rule) =>
      let ed := edited.contains m
      let counts ← match rule with
        | .skip => pure false
        | .derived => pure !ed
        | .header => if ed && da.isSome && db.isSome then (!·) <$> sameHeader m k else pure true
        | .raw => pure true
      if counts then
        unless mods.contains m do order := order.push m
        let label := if k == "olean" && db.isNone then "missing"
          else if k == "log" && !(a.logs.contains p && b.logs.contains p) then "trace" else k
        mods := mods.insert m (((mods[m]?).getD #[]).push label)
    | none =>
      if p.endsWith ".hash" && o.files.contains (p.take (p.length - 5)).copy then continue
      if let some ms := o.libOf? p then
        if edited.any ms.contains then continue
      files := files.push (relTo root p)
  let kinds := #["missing", "olean", "ilean", "c", "olean.private", "olean.server", "ir", "ir.sig", "log", "trace",
    "usage", "resolved", "usekey", "usepack", "c.o.export", "c.o.noexport", "bc", "bc.o", "dynlib"]
  let rank (k : String) : Nat := (kinds.findIdx? (· == k)).getD kinds.size
  return { modules := order.map (fun m => (m, ((mods[m]?).getD #[]).qsort fun x y => rank x < rank y)), files }

/-- The files of module `m` in snapshot `s` but those its rule skips, by kind, with their digests. -/
def outputsIn (s : Snapshot) (o : Owners) (m : Name) : Array (String × String) :=
  ((o.byModule[m]?).getD #[]).filterMap fun (k, p, r) => if r == .skip then none else (s.digests[p]?).map (k, ·)

/-- The variables of this process's environment, sorted by name, each with the bytes of its value: from
`/proc/self/environ`, or else from `env -0`. -/
def processEnv : IO (Array (String × ByteArray)) := do
  let bytes ← match ← (IO.FS.readBinFile ⟨"/proc/self/environ"⟩).toBaseIO with
    | .ok b => pure b
    | .error _ => do
      let out ← IO.Process.output { cmd := "env", args := #["-0"] }
      if out.exitCode != 0 then
        throw <| IO.userError s!"cannot list the environment: `env -0` exits {out.exitCode}"
      pure out.stdout.toUTF8
  let mut out : Array (String × ByteArray) := #[]
  let mut start := 0
  for i in [0:bytes.size] do
    if bytes[i]! == 0 then
      let entry := bytes.extract start i
      let mut eq := 0
      while eq < entry.size && entry[eq]! != 61 do eq := eq + 1
      if let some name := String.fromUTF8? (entry.extract 0 eq) then
        out := out.push (name, entry.extract (eq + 1) entry.size)
      start := i + 1
  return out.qsort (·.1 < ·.1)

/-- The supervisor each build of `verify` runs under (`python3 -c containScript LEFT CMD ARG...`). It makes itself the
child subreaper of every process the build starts (`prctl(PR_SET_CHILD_SUBREAPER)`, Linux), runs `CMD ARG...`, and
once that exits kills every process the build left, which the kernel re-parents to it whatever session it is in,
until none is left. SIGTERM (`verify` stopped) kills `CMD` at once, and then the same. It writes each process it
killed to `LEFT`, its pid and command line, one per line, and exits as `CMD` did; it writes `unsupported: <why>` and
exits 125 when it cannot be the subreaper. -/
def containScript : String := "import ctypes, os, signal, sys
left = sys.argv[1]
libc = ctypes.CDLL(None, use_errno=True)
if libc.prctl(36, 1, 0, 0, 0) != 0:
    open(left, 'w').write('unsupported: prctl(PR_SET_CHILD_SUBREAPER) fails, errno %d\\n' % ctypes.get_errno())
    sys.exit(125)
child, termed = [], []
def term(signum, frame):
    termed.append(signum)
    for c in child:
        try:
            os.kill(c, signal.SIGKILL)
        except ProcessLookupError:
            pass
signal.signal(signal.SIGTERM, term)
pid = os.fork()
if pid == 0:
    try:
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        os.execvp(sys.argv[2], sys.argv[2:])
    finally:
        os._exit(127)
child.append(pid)
if termed:
    term(signal.SIGTERM, None)
rc = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
me, found = os.getpid(), []
def reap():
    while True:
        try:
            if os.waitpid(-1, os.WNOHANG)[0] == 0:
                return
        except ChildProcessError:
            return
def kids():
    out = []
    for d in os.listdir('/proc'):
        if d.isdigit():
            try:
                s = open('/proc/%s/stat' % d).read()
            except OSError:
                continue
            f = s[s.rindex(')') + 2:].split()
            if int(f[1]) == me and f[0] != 'Z':
                out.append(int(d))
    return out
while True:
    reap()
    ks = kids()
    if not ks:
        break
    for k in ks:
        try:
            cmd = open('/proc/%d/cmdline' % k, 'rb').read().replace(b'\\0', b' ').decode(errors='replace').strip()
        except OSError:
            cmd = '?'
        found.append('%d %s' % (k, cmd))
        try:
            os.kill(k, signal.SIGKILL)
        except ProcessLookupError:
            pass
    while True:
        try:
            os.waitpid(-1, 0)
        except ChildProcessError:
            break
open(left, 'w').write(''.join(x + '\\n' for x in found))
sys.exit(rc if rc >= 0 else 128 - rc)
"

/-- The device, inode and link count of each file of `paths`, as `os.stat` gives them (`python3`), through the file
`list` of the paths, one per line. -/
def statFiles (paths : Array FilePath) (list : FilePath) : IO (Array (Nat × Nat × Nat)) := do
  IO.FS.writeFile list (String.join (paths.toList.map (·.toString ++ "\n")))
  let out ← IO.Process.output { cmd := "python3", args := #["-c",
    "import os, sys\nfor p in open(sys.argv[1]).read().splitlines():\n    s = os.stat(p)\n    print(s.st_dev, s.st_ino, s.st_nlink)",
    list.toString] }
  if out.exitCode != 0 then throw <| IO.userError s!"cannot stat the sources: {out.stderr}"
  let rows := (out.stdout.splitOn "\n").filter (!·.isEmpty)
  unless rows.length == paths.size do throw <| IO.userError "cannot stat the sources: not one row per file"
  rows.toArray.mapM fun r => match (r.splitOn " ").map String.toNat? with
    | [some d, some i, some n] => pure (d, i, n)
    | _ => throw <| IO.userError s!"cannot stat the sources: {r}"

/-- The environment of each compile Lake records under `dir` (`LAKE_COMPILE_ENV_DIR`, `Lake.compileLeanModule`): by
its source's canonical path (`canonPath`), each variable with the digest (`fileDigestOf`) of its value, sorted by
name. -/
def compileEnvs (canon : FilePath → IO String) (dir : FilePath) :
    IO (Std.HashMap String (Array (String × String))) := do
  let mut out : Std.HashMap String (Array (String × String)) := {}
  unless ← dir.isDir do return out
  for e in ← dir.readDir do
    let text ← IO.FS.readFile e.path
    let path :: rest := text.splitOn "\n" | continue
    let mut vars : Array (String × String) := #[]
    for entry in ("\n".intercalate rest).splitOn "\x00" do
      match entry.splitOn "=" with
      | k :: v => unless k.isEmpty do vars := vars.push (k, fileDigestOf ("=".intercalate v).toUTF8)
      | [] => pure ()
    out := out.insert (← canon ⟨path⟩) (vars.qsort (·.1 < ·.1))
  return out

/-- `n` without its prefix `p`: a facet's name without its kind. -/
def dropNamePrefix (n p : Name) : Name :=
  (n.components.drop p.components.length).foldl (· ++ ·) .anonymous

/-- The patch of a verified row: its file, relative to the workspace; the digests of its source before and after the
edit; the edit (`editSource`), its imports blanked and those added; and each line the edit changed. -/
def patchJson (file : String) (orig edited : ByteArray) (remove add : Array Name) : Json :=
  let lines (b : ByteArray) : Array String := (((String.fromUTF8? b).getD "").splitOn "\n").toArray
  let a := lines orig
  let e := lines edited
  let changed := (List.range (max a.size e.size)).toArray.filterMap fun i =>
    let x := a[i]?.getD ""
    let y := e[i]?.getD ""
    if x == y then none else some (Json.mkObj [("line", toJson (i + 1)), ("before", .str x), ("after", .str y)])
  Json.mkObj [("file", .str file), ("before", .str (fileDigestOf orig)), ("after", .str (fileDigestOf edited)),
    ("remove", namesJson remove), ("add", namesJson add), ("lines", .arr changed)]

/-- The import commands of a header, each with the module it names and its byte range in the source. -/
partial def importCommands (stx : Syntax) : Array (Name × Nat × Nat) :=
  if stx.getKind == ``Lean.Parser.Module.import then
    match stx.find? (·.isIdent), stx.getPos?, stx.getTailPos? with
    | some id, some p, some t => #[(id.getId, p.byteIdx, t.byteIdx)]
    | _, _, _ => #[]
  else
    stx.getArgs.foldl (fun acc a => acc ++ importCommands a) #[]

/-- The local build graph of the workspace: every module its libraries list, the root of every executable of the root
package, the modules `roots` (Lake builds `+M` for any module it finds), every module of `names` it builds, and every
local module those import, transitively, as Lake finds them (`Workspace.findModule?`); with each module's imports as
its source's header gives them. A library builds its roots' local imports though it does not list them, so the graph
holds every importer that a build of the workspace's modules reaches, from any library's or executable's root. A
dependency's executables are left out: no build of the root package builds them, and a dependency cannot import the
root package's modules. The third component lists the modules whose source does not exist (a source a build
generates, before a build): their imports are unknown. -/
def buildGraph (ws : Workspace) (names : Array Name) (roots : Array Module := #[]) :
    IO (Array Module × Std.HashMap Name (Array Name) × Array Module) := do
  let mut seen : Std.HashSet Name := {}
  let mut todo : Array Module := #[]
  for pkg in ws.packages do
    for lib in pkg.leanLibs do
      for m in ← lib.getModuleArray do
        unless seen.contains m.name do
          seen := seen.insert m.name
          todo := todo.push m
  for exe in ws.root.leanExes do
    unless seen.contains exe.root.name do
      seen := seen.insert exe.root.name
      todo := todo.push exe.root
  for m in roots do
    unless seen.contains m.name do
      seen := seen.insert m.name
      todo := todo.push m
  for n in names do
    unless seen.contains n do
      if let some m := ws.findModule? n then
        seen := seen.insert n
        todo := todo.push m
  let mut graph : Std.HashMap Name (Array Name) := {}
  let mut missing : Array Module := #[]
  let mut k := 0
  while h : k < todo.size do
    let m := todo[k]
    k := k + 1
    unless ← m.leanFile.pathExists do
      missing := missing.push m
      graph := graph.insert m.name #[]
      continue
    let text ← IO.FS.readFile m.leanFile
    let (header, _, _) ← Parser.parseHeader (Parser.mkInputContext text m.leanFile.toString)
    let imps := (importCommands header.raw).map (·.1)
    graph := graph.insert m.name imps
    for i in imps do
      unless seen.contains i do
        if let some d := ws.findModule? i then
          seen := seen.insert i
          todo := todo.push d
  return (todo, graph, missing)

/-- The declaration `--plant` appends to its module, after its last line. -/
def plantedDecl : String := "\ntheorem usageImportsPlanted : True := trivial\n"

/-- `src`, the source of a module at `path`, with an edit applied so that every position in it stays: each import
command of a module of `remove` overwritten with spaces, newlines kept; an `import` of each module of `add` written
after the header's last import command, on its line; and, with `plant`, `plantedDecl` after its last line. -/
def editSource (path : FilePath) (src : ByteArray) (remove add : Array Name) (plant : Bool) : IO ByteArray := do
  let some text := String.fromUTF8? src | throw <| IO.userError s!"{path} is not UTF-8"
  let (header, _, msgs) ← Parser.parseHeader (Parser.mkInputContext text path.toString)
  if msgs.hasErrors then throw <| IO.userError s!"the header of {path} does not parse"
  let cmds := importCommands header.raw
  for m in remove do
    unless cmds.any (·.1 == m) do
      throw <| IO.userError s!"{path} has no import of {m}, which the report drops"
  let mut bytes := src
  let mut last := 0
  for (m, p, t) in cmds do
    last := max last t
    if remove.contains m then
      for k in [p:t] do
        if bytes[k]! != 10 then bytes := bytes.set! k 32
  unless add.isEmpty do
    let ins := String.join (add.toList.map fun m => s!" import {m}")
    bytes := bytes.extract 0 last ++ ins.toUTF8 ++ bytes.extract last bytes.size
  if plant then bytes := bytes ++ plantedDecl.toUTF8
  return bytes

/-- The lines of a module's `.c` that its header does not decide: without `// Imports:`, the declarations of its
imports' initializers, and the calls to them with the two lines after each (`Lean.IR.EmitC.emitInitFn`). -/
def maskC (text : String) : Array String := Id.run do
  let lines := (text.splitOn "\n").toArray
  let mut out := #[]
  let mut i := 0
  while i < lines.size do
    let l := lines[i]!
    if l.startsWith "// Imports:" || (l.startsWith "lean_object* initialize_" && l.endsWith "(uint8_t builtin);") then
      i := i + 1
    else if l.startsWith "res = initialize_" && l.endsWith "(builtin);" &&
        lines[i + 1]? == some "if (lean_io_result_is_error(res)) return res;" &&
        lines[i + 2]? == some "lean_dec_ref(res);" then
      i := i + 3
    else
      out := out.push l
      i := i + 1
  return out

/-- The bytes of the `.olean` at `src` of module `mod`, saved again to `dst` with no imports. Its region stays mapped:
an object of it may still be referenced when this returns. -/
def oleanWithoutImports (mod : Name) (src dst : FilePath) : IO ByteArray := do
  let (md, _) ← readModuleData src
  saveModuleData dst mod { md with imports := #[] }
  IO.FS.readBinFile dst

/-- Whether the outputs of kind `k` at `a` and `b` of module `mod`, whose header an edit changed, are the same but for
that header: an `.olean` saved again with no imports, an `.ilean` without `directImports`, a `.c` masked (`maskC`). -/
def sameButHeader (mod : Name) (k : String) (a b tmp : FilePath) : IO Bool := do
  match k with
  | "olean" => return (← oleanWithoutImports mod a (tmp / "a.olean")) == (← oleanWithoutImports mod b (tmp / "b.olean"))
  | "ilean" =>
    let masked (p : FilePath) : IO String := do
      match Json.parse (← IO.FS.readFile p) with
      | .ok v => return (v.setObjVal! "directImports" .null).compress
      | .error e => throw <| IO.userError s!"{p} is not JSON: {e}"
    return (← masked a) == (← masked b)
  | "c" => return maskC (← IO.FS.readFile a) == maskC (← IO.FS.readFile b)
  | _ => return false

/-- A round of `verify` (`INTERFACE.md`, section `verify`): the sources with the proposals of `edited`, built twice;
`tried` is the group of candidates the round adds to those already verified together. -/
structure Round where
  kind : String
  /-- The pass the round is in: 1, and one more after each restored build that made verified proposals invalid. -/
  pass : Nat := 1
  edited : Array Name
  tried : Array Name
  /-- The exit codes of the round's two builds. -/
  builds : UInt32 × UInt32
  /-- What differs between the round's two builds, and the proposals that made invalid; such a round compares
  nothing with the baseline. -/
  repeatDiff : Diff := {}
  invalid : Array Name := #[]
  built : Array (Name × Array (String × String)) := #[]
  /-- Each module that differs from the baseline, the kinds of its files that differ, and the proposals it blamed. -/
  differ : Array (Name × Array String × Array Name) := #[]
  /-- Each other file that differs from the baseline, and the proposals it blamed. -/
  differFiles : Array (String × Array Name) := #[]
  /-- Each module outside the round's cone with the kinds of its outputs that differ from the baseline and differed
  between the round's compile of it and a compile again on the round's sources (step 7): not compared. -/
  excepted : Array (Name × Array String) := #[]
  dropped : Array Name := #[]
  /-- Whether nothing named a candidate for what differs, so the group was split in halves. -/
  split : Bool := false
  /-- The milliseconds of the round's two builds, and of the two snapshots after them. -/
  ms : Array Nat × Array Nat := (#[], #[])

def outputsJson (ds : Array (String × String)) : Json := Json.mkObj (ds.toList.map fun (k, d) => (k, .str d))

def Round.json (r : Round) : Json := Json.mkObj [
  ("kind", .str r.kind), ("pass", toJson r.pass), ("edited", namesJson r.edited), ("tried", namesJson r.tried),
  ("build", toJson r.builds.1.toNat),
  ("repeat", toJson r.builds.2.toNat), ("nondeterministic", .arr r.repeatDiff.json),
  ("invalid", namesJson r.invalid),
  ("built", .arr <| r.built.map fun (m, ds) => Json.mkObj [("name", nameJson m), ("outputs", outputsJson ds)]),
  ("differ", .arr <| r.differ.map (fun (m, ks, b) =>
      Json.mkObj [("name", nameJson m), ("outputs", .arr (ks.map .str)), ("blamed", namesJson b)]) ++
    r.differFiles.map fun (p, b) => Json.mkObj [("path", .str p), ("blamed", namesJson b)]),
  ("excepted", .arr <| r.excepted.map fun (m, ks) =>
    Json.mkObj [("name", nameJson m), ("outputs", .arr (ks.map .str))]),
  ("dropped", namesJson r.dropped), ("split", toJson r.split),
  ("ms", Json.mkObj [("build", toJson r.ms.1), ("snapshot", toJson r.ms.2)])]

/-- Round `n` in brief, for the progress log as soon as it ends (`INTERFACE.md`, Progress): its counts, and the first
20 entries of what differed between its two builds (`nondeterministic`), of what differed from the baseline with what
it blamed (`differ`, modules then other files), of what it excepted, and of what it made invalid or dropped. -/
def Round.brief (r : Round) (n : Nat) : Json :=
  let first {α : Type} (xs : Array α) : Array α := xs.extract 0 20
  Json.mkObj [
    ("round", toJson n), ("kind", .str r.kind), ("pass", toJson r.pass), ("tried", toJson r.tried.size),
    ("edited", toJson r.edited.size), ("build", toJson r.builds.1.toNat), ("repeat", toJson r.builds.2.toNat),
    ("nondeterministic", toJson (r.repeatDiff.modules.size + r.repeatDiff.files.size)),
    ("nondeterministicFirst", .arr (first r.repeatDiff.json)),
    ("differ", toJson (r.differ.size + r.differFiles.size)),
    ("differFirst", .arr <| (first (r.differ.map fun ((m, ks, b) : Name × Array String × Array Name) =>
        Json.mkObj [("name", nameJson m), ("outputs", .arr (ks.map .str)), ("blamed", toJson b.size)]) ++
      r.differFiles.map fun ((p, b) : String × Array Name) =>
        Json.mkObj [("path", .str p), ("blamed", toJson b.size)]).extract 0 20),
    ("excepted", toJson r.excepted.size),
    ("exceptedFirst", .arr <| (first r.excepted).map fun (m, ks) =>
      Json.mkObj [("name", nameJson m), ("outputs", .arr (ks.map .str))]),
    ("invalid", toJson r.invalid.size), ("invalidFirst", namesJson (first r.invalid)),
    ("dropped", toJson r.dropped.size), ("droppedFirst", namesJson (first r.dropped)), ("split", toJson r.split)]

/-- `st` with each of `names` that it does not hold given the state `s` and the reason `reason`. -/
def markAll (st : Std.HashMap Name (String × String)) (names : Array Name) (s reason : String) :
    Std.HashMap Name (String × String) :=
  names.foldl (fun st n => if st.contains n then st else st.insert n (s, reason)) st

/-- The scope of a `verify --scope` run (`INTERFACE.md`, section `verify`, step 14): the targets in it, by package
(`Package.baseName`) and name, the packages in it whole, and the local modules of its closure. -/
structure Scope where
  targets : Std.HashSet (Name × Name) := {}
  packages : Std.HashSet Name := {}
  modules : Std.HashSet Name := {}

/-- What a build key of a `needs` list of package `pkg` names: a module, a whole package, or a target of a package. -/
inductive NeedItem where
  | module (m : Name)
  | package (p : Name)
  | target (p t : Name)
  deriving Inhabited

partial def needItems (pkg : Name) (k : BuildKey) : Array NeedItem :=
  match k with
  | .module m => #[.module m]
  | .packageModule _ m => #[.module m]
  | .package p => #[.package (if p.isAnonymous then pkg else p)]
  | .packageTarget p t => #[.target (if p.isAnonymous then pkg else p) t]
  | .facet t _ => needItems pkg t

/-- The package of the workspace named `n`, by its name or its original name. -/
def findPackage? (ws : Workspace) (n : Name) : Option Package :=
  ws.packages.find? fun p => p.baseName == n || p.origName == n

/-- The item of the target spec `s` (`lake build`'s: `+Mod`, `@pkg`, `@pkg/target`, `@/target`, `pkg/target` or
`target`, each with an optional `:facet`, which the scope does not distinguish). -/
def parseScopeSpec (ws : Workspace) (s : String) : IO NeedItem := do
  let base := ((s.splitOn ":")[0]?).getD s
  let nameOf (str : String) : IO Name := do
    let chars := (str.foldl (fun (acc : Array Char) c => acc.push c) #[]).toList
    let some cs := nameComponents chars | throw <| IO.userError s!"`--scope {s}`: `{str}` is not a name"
    return cs.foldl Name.mkStr .anonymous
  if base.startsWith "+" then
    return .module (← nameOf (base.drop 1).copy)
  else if base.startsWith "@" then
    match (base.drop 1).copy.splitOn "/" with
    | [p] => return .package (← if p.isEmpty then pure ws.root.baseName else nameOf p)
    | [p, t] => return .target (← if p.isEmpty then pure ws.root.baseName else nameOf p) (← nameOf t)
    | _ => throw <| IO.userError s!"`--scope {s}` is not a target spec"
  else
    match base.splitOn "/" with
    | [t] => return .target ws.root.baseName (← nameOf t)
    | [p, t] => return .target (← nameOf p) (← nameOf t)
    | _ => throw <| IO.userError s!"`--scope {s}` is not a target spec"

/-- The scope of the target specs `specs` (`parseScopeSpec`), in the workspace `ws` whose local import graph is
`graph`. Its targets are those named, and, to a fixed point, those of the `needs` of every library or executable in it
and of the library of every module in it, which Lake builds before those modules; its packages are those named whole;
its modules, the modules of its libraries, the roots of its executables, the modules named, and every local module
they import. -/
partial def resolveScope (ws : Workspace) (graph : Std.HashMap Name (Array Name)) (specs : Array String) :
    IO Scope := do
  let mut sc : Scope := {}
  let mut todo : Array NeedItem := #[]
  for s in specs do todo := todo.push (← parseScopeSpec ws s)
  let mut libsDone : Std.HashSet (Name × Name) := {}
  repeat
    let mut seeds : Array Name := #[]
    while !todo.isEmpty do
      let item := todo.back!
      todo := todo.pop
      match item with
      | .module m =>
        unless (ws.findTargetModule? m).isSome do throw <| IO.userError s!"`--scope`: no module {m} in the workspace"
        -- `verify` seeds its build graph with each `+M` (as with `--roots`); a seed it lacks would leave the scope
        -- empty, so it is refused
        unless graph.contains m do
          throw <| IO.userError s!"`--scope`: the module {m} is not in the build graph"
        seeds := seeds.push m
      | .package p =>
        let some pkg := findPackage? ws p | throw <| IO.userError s!"`--scope`: no package {p} in the workspace"
        unless sc.packages.contains pkg.baseName do
          sc := { sc with packages := sc.packages.insert pkg.baseName }
          for d in pkg.targetDecls do todo := todo.push (.target pkg.baseName d.name)
      | .target p t =>
        let some pkg := findPackage? ws p | throw <| IO.userError s!"`--scope`: no package {p} in the workspace"
        if sc.targets.contains (pkg.baseName, t) then continue
        unless pkg.targetDecls.any (·.name == t) do
          throw <| IO.userError s!"`--scope`: no target {t} in the package {pkg.baseName}"
        sc := { sc with targets := sc.targets.insert (pkg.baseName, t) }
        if let some lib := pkg.findLeanLib? t then
          for m in ← lib.getModuleArray do seeds := seeds.push m.name
          for k in lib.config.needs do todo := todo ++ needItems pkg.baseName k
        else if let some exe := pkg.findLeanExe? t then
          seeds := seeds.push exe.root.name
          for k in exe.config.needs do todo := todo ++ needItems pkg.baseName k
    -- The modules: the seeds and every local module they import
    let mut stack := seeds
    let mut mods := sc.modules
    while !stack.isEmpty do
      let m := stack.back!
      stack := stack.pop
      if mods.contains m || !graph.contains m then continue
      mods := mods.insert m
      stack := stack ++ (graph[m]?).getD #[]
    sc := { sc with modules := mods }
    -- The `needs` of the library of each module in the scope: Lake builds them before the module
    for m in mods do
      if let some mod := ws.findModule? m then
        let key := (mod.lib.pkg.baseName, mod.lib.name)
        unless libsDone.contains key do
          libsDone := libsDone.insert key
          for k in mod.lib.config.needs do todo := todo ++ needItems mod.lib.pkg.baseName k
    if todo.isEmpty then break
  return sc

/-- A dependent of an edited module outside the scope: its kind (`module`, `lean_lib`, `lean_exe`, `extern_lib`,
`target`, `facet`); how messages name it; how the verification names it (`id`: `module`, or `package` and `target`,
with `facet` for a facet, each the JSON array of the components of the name, so that it reads back exactly); and, for
an opaque dependent, the target spec that builds it, in `lake build`'s syntax with escaped names (`Name.toString`),
which Lake reads back exactly (`String.toName`). -/
structure Dependent where
  kind : String
  display : String
  id : List (String × Json)
  spec : String := ""

/-- The dependents outside scope `sc` whose builds Lake cannot see the reads of: every custom target and external
library outside the scope (an input file or directory reads no module's outputs, and is not one), every custom facet
of a library, executable, external library or custom target outside the scope, and every custom package facet of a
package not in the scope whole. -/
def opaqueDependents (ws : Workspace) (sc : Scope) (custom : Array (Name × Name)) : Array Dependent := Id.run do
  let mut out : Array Dependent := #[]
  let outside (p t : Name) : Bool := !sc.packages.contains p && !sc.targets.contains (p, t)
  for pkg in ws.packages do
    let p := pkg.baseName
    for d in pkg.targetDecls do
      if !outside p d.name then continue
      let id := [("package", nameJson p), ("target", nameJson d.name)]
      if d.kind == ExternLib.configKind then
        out := out.push { kind := "extern_lib", display := s!"{p}/{d.name}", id := id, spec := s!"@{p}/{d.name}" }
      else if d.kind != LeanLib.configKind && d.kind != LeanExe.configKind && d.kind != InputFile.configKind &&
          d.kind != InputDir.configKind then
        out := out.push { kind := "target", display := s!"{p}/{d.name}", id := id, spec := s!"@{p}/{d.name}" }
    for (kind, facet) in custom do
      if kind == Module.facetKind then continue
      if kind == Package.facetKind then
        unless sc.packages.contains p do
          out := out.push
            { kind := "facet", display := s!"@{p}:{facet}",
              id := [("package", nameJson p), ("facet", nameJson facet)], spec := s!"@{p}:{facet}" }
      else
        for d in pkg.targetDecls do
          if d.kind == kind && outside p d.name then
            out := out.push
              { kind := "facet", display := s!"{p}/{d.name}:{facet}",
                id := [("package", nameJson p), ("target", nameJson d.name), ("facet", nameJson facet)],
                spec := s!"@{p}/{d.name}:{facet}" }
  return out

/-- The dependents outside scope `sc` of module `e`: every module of the local import graph outside the scope that
imports `e`, directly or not (`ups`, the set of `e`'s importers); every library outside the scope one of whose
modules is `e` or imports it, and every executable whose root is; and each opaque dependent (`opaqueDependents`)
whose trace (`traced`, by spec: the modules whose outputs its build fetched, which a fetch of an importer's outputs
includes) holds `e`, or that has no trace (its build failed, or its trace held a name that does not read back). -/
def outsideDependents (ws : Workspace) (sc : Scope) (libMods : Array (Name × Name × Array Name))
    (opaques : Array Dependent) (traced : Std.HashMap String (Except String (Std.HashSet Name)))
    (e : Name) (ups : Std.HashSet Name) : Array Dependent := Id.run do
  let mut out : Array Dependent := #[]
  for m in (ups.toArray.filter (!sc.modules.contains ·)).qsort nameLt do
    out := out.push { kind := "module", display := toString m, id := [("module", nameJson m)] }
  let reaches (m : Name) : Bool := m == e || ups.contains m
  let outside (p t : Name) : Bool := !sc.packages.contains p && !sc.targets.contains (p, t)
  for (p, t, ms) in libMods do
    if outside p t && ms.any reaches then
      out := out.push
        { kind := "lean_lib", display := s!"{p}/{t}", id := [("package", nameJson p), ("target", nameJson t)] }
  for pkg in ws.packages do
    let p := pkg.baseName
    for exe in pkg.leanExes do
      if outside p exe.name && reaches exe.root.name then
        out := out.push
          { kind := "lean_exe", display := s!"{p}/{exe.name}",
            id := [("package", nameJson p), ("target", nameJson exe.name)] }
  for d in opaques do
    match traced[d.spec]? with
    | some (.ok mods) => if mods.contains e then out := out.push d
    | some (.error why) =>
      out := out.push { d with display := s!"{d.display} (untraced: {why})", id := d.id ++ [("untraced", .str why)] }
    | none => out := out.push { d with display := s!"{d.display} (untraced)", id := d.id ++ [("untraced", .str "")] }
  return out

/-- `verify --coverage` (`INTERFACE.md`, section `verify`, step 15): no build. For each library of the root package
taken as the scope (`@/<lib>`), and for `extra` (the `--scope` specs, with the targets given) when not empty, what a
scoped run could verify, from the build graph of the whole workspace (`graph0`) and the report's edited modules:
the modules of the scope and of its cone, the proposals inside it, how many of those have a dependent of each kind
outside it (`outsideDependents`: module, `lean_lib`, `lean_exe`), how many opaque dependents lie outside it (each
needs a trace, which this mode does not build), and how many proposals are verifiable: under the rule, assuming every
opaque dependent's trace clears them (an upper bound), and under the hypothetical rule where a library outside the
scope is a dependent only through a module of it that imports the edited module, not by holding it. -/
def coverage (ws : Workspace) (graph0 : Std.HashMap Name (Array Name)) (edited : Array Name)
    (custom : Array (Name × Name)) (extra : Array String) : IO Json := do
  let names : Array Name := (graph0.fold (init := #[]) fun acc k _ => acc.push k).qsort nameLt
  let mut idx : Std.HashMap Name Nat := {}
  for h : i in [0:names.size] do idx := idx.insert names[i] i
  let mut eIdx : Std.HashMap Name Nat := {}
  for h : j in [0:edited.size] do eIdx := eIdx.insert edited[j] j
  let ne := edited.size
  -- The nodes in an order where every module comes after its imports (a depth-first postorder)
  let mut state : Array UInt8 := Array.replicate names.size 0
  let mut order : Array Nat := #[]
  for root in [0:names.size] do
    if state[root]! != 0 then continue
    state := state.set! root 1
    let mut stack : Array (Nat × Nat) := #[(root, 0)]
    while !stack.isEmpty do
      let (n, k) := stack.back!
      let imps := (graph0[names[n]!]?).getD #[]
      if h : k < imps.size then
        stack := stack.set! (stack.size - 1) (n, k + 1)
        if let some c := idx[imps[k]]? then
          if state[c]! == 0 then
            state := state.set! c 1
            stack := stack.push (c, 0)
      else
        state := state.set! n 2
        order := order.push n
        stack := stack.pop
  -- For each module, the edited modules that it is or that its closure holds
  let mut reach : Array Bits := Array.replicate names.size (Bits.zeros ne)
  for n in order do
    let mut b := reach[n]!
    if let some j := eIdx[names[n]!]? then b := b.set j
    for i in (graph0[names[n]!]?).getD #[] do
      if let some c := idx[i]? then b := b.union reach[c]!
    reach := reach.set! n b
  -- The edited modules each library holds or imports, and each executable of the root package
  let mut libReach : Array (Name × Name × Bits) := #[]
  for pkg in ws.packages do
    for lib in pkg.leanLibs do
      let mut b := Bits.zeros ne
      for m in ← lib.getModuleArray do
        if let some n := idx[m.name]? then b := b.union reach[n]!
      libReach := libReach.push (pkg.baseName, lib.name, b)
  let mut exeReach : Array (Name × Bits) := #[]
  for exe in ws.root.leanExes do
    if let some n := idx[exe.root.name]? then exeReach := exeReach.push (exe.name, reach[n]!)
  let row (specs : Array String) : IO Json := do
    let sc ← resolveScope ws graph0 specs
    let mut inside := Bits.zeros ne
    for h : j in [0:ne] do
      if sc.modules.contains edited[j] then inside := inside.set j
    let mut byModule := Bits.zeros ne
    let mut cone := 0
    for h : n in [0:names.size] do
      if sc.modules.contains names[n] then
        if reach[n]!.meets inside then cone := cone + 1
      else
        byModule := byModule.union reach[n]!
    let mut byLib := Bits.zeros ne
    for (p, l, b) in libReach do
      unless sc.packages.contains p || sc.targets.contains (p, l) do byLib := byLib.union b
    let mut byExe := Bits.zeros ne
    for (x, b) in exeReach do
      unless sc.packages.contains ws.root.baseName || sc.targets.contains (ws.root.baseName, x) do
        byExe := byExe.union b
    let blocked := (byModule.union byLib).union byExe
    let blockedB := byModule.union byExe
    let opaques := (opaqueDependents ws sc custom).size
    return Json.mkObj [("scope", .arr (specs.map .str)), ("modules", toJson sc.modules.size),
      ("targets", toJson sc.targets.size), ("cone", toJson cone), ("inside", toJson inside.count),
      ("blocked", Json.mkObj [("module", toJson ((Bits.zeros ne).unionInter inside byModule).count),
        ("lean_lib", toJson ((Bits.zeros ne).unionInter inside byLib).count),
        ("lean_exe", toJson ((Bits.zeros ne).unionInter inside byExe).count)]),
      ("opaqueOutside", toJson opaques),
      ("verifiable", toJson (inside.diff blocked).count),
      ("verifiableIfLibByImportOnly", toJson (inside.diff blockedB).count)]
  let mut rows : Array Json := #[]
  for lib in ws.root.leanLibs do
    rows := rows.push (← row #[s!"@/{lib.name}"])
  unless extra.isEmpty do rows := rows.push (← row extra)
  return Json.mkObj [("version", toJson 1), ("modules", toJson names.size), ("edited", toJson ne),
    ("rows", .arr rows)]

/-- The arguments of `verify`. -/
structure VerifyArgs where
  manifest? : Option FilePath := none
  report? : Option FilePath := none
  out? : Option FilePath := none
  plant? : Option Name := none
  /-- The most rounds to run; the candidates no round decided by then are `unverified`. -/
  maxRounds? : Option Nat := none
  targets : Array String := #[]
  /-- The scope (`--scope`, repeated): the target specs whose closure, with their facets, every build is. -/
  scope : Array String := #[]
  /-- `--coverage <file>`: no build; for each library of the root package taken as the scope, and for `--scope` when
  given, what such a run could verify, written to the file. -/
  coverage? : Option FilePath := none
  /-- `--log <file>`: every progress line is also written to the file, which the record seals. -/
  log? : Option FilePath := none
  /-- `--progress-seconds <n>`: the run's memory is reported every `n` seconds, besides at each stage. -/
  progressSeconds : Nat := 60
  /-- `--roots <file>`: the `+module` specs whose closure every build is, as CI's required builds build it. -/
  roots? : Option FilePath := none
  /-- `--roots-graph <graph.json>` (repeated): CI's import graphs, whose importers of an edited module the roots'
  closure must hold. -/
  rootsGraphs : Array FilePath := #[]

def parseVerifyArgs : List String → VerifyArgs → Except String VerifyArgs
  | [], a => .ok a
  | "--manifest" :: p :: rest, a => parseVerifyArgs rest { a with manifest? := some ⟨p⟩ }
  | "--report" :: p :: rest, a => parseVerifyArgs rest { a with report? := some ⟨p⟩ }
  | "--out" :: p :: rest, a => parseVerifyArgs rest { a with out? := some ⟨p⟩ }
  | "--scope" :: t :: rest, a => parseVerifyArgs rest { a with scope := a.scope.push t }
  | "--coverage" :: p :: rest, a => parseVerifyArgs rest { a with coverage? := some ⟨p⟩ }
  | "--max-rounds" :: n :: rest, a => match n.toNat? with
    | some k => if k == 0 then .error "`--max-rounds` takes a number of rounds of at least 1"
      else parseVerifyArgs rest { a with maxRounds? := some k }
    | none => .error s!"`--max-rounds` takes a number of rounds, not `{n}`"
  | "--log" :: p :: rest, a => parseVerifyArgs rest { a with log? := some ⟨p⟩ }
  | "--roots" :: p :: rest, a => parseVerifyArgs rest { a with roots? := some ⟨p⟩ }
  | "--roots-graph" :: p :: rest, a => parseVerifyArgs rest { a with rootsGraphs := a.rootsGraphs.push ⟨p⟩ }
  | "--progress-seconds" :: n :: rest, a => match n.toNat? with
    | some k => if k == 0 then .error "`--progress-seconds` takes a number of seconds of at least 1"
      else parseVerifyArgs rest { a with progressSeconds := k }
    | none => .error s!"`--progress-seconds` takes a number of seconds, not `{n}`"
  | "--plant" :: m :: rest, a => do
    let chars := (m.foldl (fun (acc : Array Char) c => acc.push c) #[]).toList
    let some cs := nameComponents chars | .error s!"`--plant` takes a module name, not `{m}`"
    parseVerifyArgs rest { a with plant? := some (cs.foldl Name.mkStr .anonymous) }
  | arg :: rest, a =>
    if arg.startsWith "-" then .error s!"unexpected argument `{arg}`"
    else parseVerifyArgs rest { a with targets := a.targets.push arg }

/-! ## The roots of a `verify --roots` run (`INTERFACE.md`, section `verify`, step 17) -/

/-- The name that `str` spells (`Name.toString`'s form, escapes read back), or `none`. -/
def nameOfString? (str : String) : Option Name :=
  (nameComponents (str.foldl (fun (acc : Array Char) c => acc.push c) #[]).toList).map
    (·.foldl Name.mkStr .anonymous)

/-- The importers of each module of the import graph `g` (each module's imports), in `g`'s order. -/
def reverseIndex (g : Std.HashMap Name (Array Name)) : Std.HashMap Name (Array Name) :=
  g.fold (init := {}) fun acc m imps => imps.foldl (init := acc) fun acc i => acc.insert i (((acc[i]?).getD #[]).push m)

/-- Every module that imports `e`, directly or not, in the graph whose importers are `importers`. -/
def importersUp (importers : Std.HashMap Name (Array Name)) (e : Name) : Std.HashSet Name := Id.run do
  let mut seen : Std.HashSet Name := {}
  let mut todo := (importers[e]?).getD #[]
  while !todo.isEmpty do
    let m := todo.back!
    todo := todo.pop
    unless seen.contains m do
      seen := seen.insert m
      todo := todo ++ ((importers[m]?).getD #[])
  return seen

/-- For each module of the import graph `g` (each module's imports), the modules of `tracked` that import it,
directly or not, as a set over `tracked`'s indices: one pass over `g`, importers before their imports, each module
giving its set and itself to its imports, in place of one walk up the graph from each module asked about. -/
def trackedImporters (g : Std.HashMap Name (Array Name)) (tracked : Array Name) : Std.HashMap Name Bits := Id.run do
  let t := tracked.size
  let mut tIdx : Std.HashMap Name Nat := {}
  for h : k in [0:t] do tIdx := tIdx.insert tracked[k] k
  -- Imports first (a walk of each module's imports, each module after them), then taken from the last
  let mut visited : Std.HashSet Name := {}
  let mut order : Array Name := #[]
  for (s, _) in g do
    if visited.contains s then continue
    visited := visited.insert s
    let mut stack : Array (Name × Nat) := #[(s, 0)]
    while !stack.isEmpty do
      let (v, k) := stack.back!
      let imps := (g[v]?).getD #[]
      if k < imps.size then
        stack := stack.set! (stack.size - 1) (v, k + 1)
        let w := imps[k]!
        unless visited.contains w do
          visited := visited.insert w
          stack := stack.push (w, 0)
      else
        stack := stack.pop
        order := order.push v
  let mut ups : Std.HashMap Name Bits := {}
  let mut j := order.size
  while j > 0 do
    j := j - 1
    let v := order[j]!
    let mine := (ups[v]?).getD (Bits.zeros t)
    let give := match tIdx[v]? with
      | some k => mine.set k
      | none => mine
    for w in (g[v]?).getD #[] do
      ups := ups.insert w (((ups[w]?).getD (Bits.zeros t)).union give)
  return ups

/-- The members of `s` among `tracked`, `s` a set over `tracked`'s indices (`trackedImporters`). -/
def Bits.namesIn (s : Bits) (tracked : Array Name) : Std.HashSet Name :=
  s.toArrayDesc.foldl (fun acc k => acc.insert tracked[k]!) {}

/-- A CI import graph (`lean-closure-graph/2`, as machcsl's CI inventory writes it): its path and digest, how many
modules it has, and each module's imports. -/
structure CiGraph where
  path : FilePath
  digest : String
  modules : Nat
  imports : Std.HashMap Name (Array Name)

/-- Whether the graph holds the module `m`. -/
def CiGraph.holds (g : CiGraph) (m : Name) : Bool := g.imports.contains m

/-- The roots of a run: the file and its digest, its `+module` specs (each the name escaped as Lake reads it back,
`Name.toString`), by name, the modules Lake builds for them, and the CI graphs. -/
structure Roots where
  path : FilePath
  digest : String
  specs : Array String
  names : Array Name
  modules : Array Module
  graphs : Array CiGraph

/-- What every build of a `verify` run builds besides the cone's modules (`INTERFACE.md`, section `verify`), decided
once: the whole root package; a `--scope`, its specs and their scope; or CI's `--roots`, their scope. -/
inductive Plan where
  | whole
  | scope (specs : Array String) (sc : Scope)
  | roots (rr : Roots) (sc : Scope)

def Plan.scope? : Plan → Option Scope
  | .whole => none
  | .scope _ sc | .roots _ sc => some sc

/-- The roots file `path`: one `+module` spec per line (blank lines aside), each naming a module once; anything else
is refused. That each is a module of the workspace's build graph is checked once the graph is read. Each spec is made
again from the name read, escaped, so that Lake builds the module `verify` checked (`+T.altr-juart` is not one to
Lake's target specs). -/
def readRoots (path : FilePath) : IO (String × Array String × Array Name) := do
  let bytes ← IO.FS.readBinFile path
  let some text := String.fromUTF8? bytes | throw <| IO.userError s!"the `--roots` file {path} is not UTF-8"
  let mut specs : Array String := #[]
  let mut names : Array Name := #[]
  let mut seen : Std.HashSet Name := {}
  let mut n := 0
  for l in text.splitOn "\n" do
    n := n + 1
    let s := l.trimAscii.copy
    if s.isEmpty then continue
    let bad := IO.userError s!"the `--roots` file {path}, line {n}: `{s}` is not a `+module` spec"
    unless s.startsWith "+" && !s.contains ':' do throw bad
    let some m := nameOfString? (s.drop 1).copy | throw bad
    if seen.contains m then throw <| IO.userError s!"the `--roots` file {path}, line {n}: {m} again"
    seen := seen.insert m
    specs := specs.push s!"+{m.toString (escape := true)}"
    names := names.push m
  if names.isEmpty then throw <| IO.userError s!"the `--roots` file {path} names no root"
  return (fileDigestOf bytes, specs, names)

/-- The CI graph `path`: `{"schema": "lean-closure-graph/2", "modules": {module: [import, ...]}}`, each name as
`Name.toString` writes it; anything else is refused, and so are two keys that name one module (`T.Top` and
`T.«Top»`). Every check and every lookup reads its imports, one graph (`trackedImporters` takes its importers from
them). -/
def readCiGraph (path : FilePath) : IO CiGraph := do
  let bytes ← IO.FS.readBinFile path
  let bad (why : String) := IO.userError s!"the `--roots-graph` {path} is not a `lean-closure-graph/2` graph: {why}"
  let some text := String.fromUTF8? bytes | throw (bad "not UTF-8")
  let j ← match Json.parse text with
    | .ok j => pure j
    | .error e => throw (bad s!"not JSON ({e})")
  unless j.getObjValD "schema" == Json.str "lean-closure-graph/2" do
    throw (bad s!"its schema is {(j.getObjValD "schema").compress}")
  let .ok (.obj kvs) := j.getObjVal? "modules" | throw (bad "no `modules` object")
  let entries := kvs.foldl (init := (#[] : Array (String × Json))) fun acc k v => acc.push (k, v)
  let mut imports : Std.HashMap Name (Array Name) := {}
  let mut keyOf : Std.HashMap Name String := {}
  for (k, v) in entries do
    let some m := nameOfString? k | throw (bad s!"`{k}` is not a module name")
    if let some k0 := keyOf[m]? then throw (bad s!"the keys `{k0}` and `{k}` both name {m}")
    keyOf := keyOf.insert m k
    let .ok imps := v.getArr? | throw (bad s!"the imports of {k} are not an array")
    let out ← imps.mapM fun i => do
      let .ok s := i.getStr? | throw (bad s!"an import of {k} is not a string")
      let some im := nameOfString? s | throw (bad s!"`{s}`, an import of {k}, is not a module name")
      pure im
    imports := imports.insert m out
  return { path, digest := fileDigestOf bytes, modules := entries.size, imports }

/-! ## The progress and the seal of a `verify` run (`INTERFACE.md`, section `verify`, Progress and the record) -/

/-- Every process descending from `root`, from each process's parent in `/proc/<pid>/stat` (Linux; none elsewhere). -/
def descendants (root : Nat) : IO (Array Nat) := do
  let entries ← try (⟨"/proc"⟩ : FilePath).readDir catch _ => return #[]
  let mut kids : Std.HashMap Nat (Array Nat) := {}
  for e in entries do
    let some pid := e.fileName.toNat? | continue
    let stat ← try IO.FS.readFile (e.path / "stat") catch _ => continue
    -- the fields after the command, which is in parentheses and may hold any character
    match ((stat.splitOn ")").getLastD "").trimAscii.copy.splitOn " " with
    | _ :: ppid :: _ =>
      if let some p := ppid.toNat? then kids := kids.insert p (((kids[p]?).getD #[]).push pid)
    | _ => pure ()
  let mut out : Array Nat := #[]
  let mut seen : Std.HashSet Nat := ({} : Std.HashSet Nat).insert root
  let mut todo := (kids[root]?).getD #[]
  while !todo.isEmpty do
    let p := todo.back!
    todo := todo.pop
    if seen.contains p then continue
    seen := seen.insert p
    out := out.push p
    todo := todo ++ ((kids[p]?).getD #[])
  return out

/-- The state of a run that its progress lines and its record report. -/
structure RunState where
  stage : String := "start"
  /-- The process of the build that runs now, which SIGTERM stops. -/
  child? : Option UInt32 := none
  signal? : Option String := none
  peakRss : Nat := 0
  peakChildRss : Nat := 0
  peakChild : String := ""

/-- A run's progress and seal: each line goes to the standard error and to the log (`--log`), each under `lock`; the
record (`--out`) is written whole and renamed into place, each time with the log's digest and count of lines. -/
structure Monitor where
  t0 : Nat
  out? : Option FilePath
  log? : Option (FilePath × IO.FS.Handle)
  lock : Std.BaseMutex
  state : IO.Ref RunState
  lines : IO.Ref Nat
  running : IO.Ref Bool
  sigterm : Std.Internal.UV.Signal

namespace Monitor

def locked {α : Type} (mon : Monitor) (act : IO α) : IO α := do
  mon.lock.lock
  try act finally mon.lock.unlock

def elapsed (mon : Monitor) : IO Nat := return (← IO.monoMsNow) - mon.t0

/-- One line, `usage-imports verify: MSG`; the caller holds the lock. -/
def emitLocked (mon : Monitor) (msg : String) : IO Unit := do
  let line := s!"usage-imports verify: {msg}"
  let err ← IO.getStderr
  err.putStrLn line
  err.flush
  if let some (_, h) := mon.log? then
    h.putStrLn line
    h.flush
    mon.lines.modify (· + 1)

def emit (mon : Monitor) (msg : String) : IO Unit := mon.locked (mon.emitLocked msg)

/-- The memory line: verify's resident set and peak, and its largest descendant's resident set; the peaks are kept. -/
def memory (mon : Monitor) : IO Unit := do
  let me := (← IO.Process.getPID).toNat
  let self? ← procMem me
  let mut largest : Option (Nat × ProcMem) := none
  let ds ← descendants me
  for d in ds do
    if let some pm ← procMem d then
      if largest.all (·.2.rss < pm.rss) then largest := some (d, pm)
  let st ← mon.state.modifyGet fun st =>
    let st := { st with peakRss := max st.peakRss ((self?.map (·.peak)).getD 0) }
    let st := match largest with
      | some (_, pm) =>
        if pm.rss > st.peakChildRss then { st with peakChildRss := pm.rss, peakChild := pm.name } else st
      | none => st
    (st, st)
  let head := s!"memory in {st.stage} at {← mon.elapsed} ms"
  match self? with
  | none => mon.emit s!"{head}: unknown (no /proc/<pid>/status)"
  | some s =>
    let child := match largest with
      | some (d, pm) => s!"largest child {d} {pm.name} rss {pm.rss} bytes of {ds.size} descendants"
      | none => "no child"
    mon.emit s!"{head}: rss {s.rss} bytes, peak {s.peak} bytes; {child}"

/-- The record's `run`: the time, the stage, the signal, the peaks and the log by its digest and count of lines. The
caller holds the lock, so the log is the one the record names. -/
def runJsonLocked (mon : Monitor) : IO Json := do
  let st ← mon.state.get
  let log ← match mon.log? with
    | none => pure Json.null
    | some (p, _) => do
      let bytes ← IO.FS.readBinFile p
      pure <| Json.mkObj [("path", .str p.toString), ("sha256", .str (sha256Bytes bytes).hex),
        ("lines", toJson (← mon.lines.get))]
  return Json.mkObj [("elapsedMs", toJson (← mon.elapsed)), ("stage", .str st.stage),
    ("signal", st.signal?.elim .null .str), ("peakRssBytes", toJson st.peakRss),
    ("peakChildRssBytes", toJson st.peakChildRss), ("peakChild", .str st.peakChild), ("log", log)]

/-- The record `body` with the run's fields, written to `<out>.partial` and renamed to `out`, so that a reader, or a
run killed while it writes, sees a whole record. The caller holds the lock. -/
def writeLocked (mon : Monitor) (body : Array (String × Json)) : IO Unit := do
  let some out := mon.out? | return
  let v := Json.mkObj (body.toList ++ [("run", ← mon.runJsonLocked)])
  let part : FilePath := ⟨out.toString ++ ".partial"⟩
  IO.FS.writeFile part (v.compress ++ "\n")
  IO.FS.rename part out

/-- A record of a run that has not ended well: no rows, and one error, `reason`, so that `apply` takes nothing. -/
def incomplete (reason : String) : Array (String × Json) :=
  #[("version", toJson 1), ("status", .str "incomplete"), ("reason", .str reason), ("rows", .arr #[]),
    ("errors", .arr #[Json.mkObj [("module", .null), ("reason", .str reason)]])]

/-- The stage `name` begins: SIGTERM, if received, stops the run here; else the stage line, the memory line, and the
record marked incomplete, which a run killed in this stage leaves. -/
def stage (mon : Monitor) (name : String) : IO Unit := do
  if let some s := (← mon.state.get).signal? then
    throw <| IO.userError s!"stopped by {s} in stage {(← mon.state.get).stage}"
  mon.state.modify ({ · with stage := name })
  mon.emit s!"stage {name} at {← mon.elapsed} ms"
  mon.memory
  mon.locked <| mon.writeLocked (incomplete s!"the run was in stage {name} when this record was written")

/-- The process of the build that runs now (`none` once it ended), which SIGTERM stops. -/
def setChild (mon : Monitor) (pid? : Option UInt32) : IO Unit :=
  mon.state.modify ({ · with child? := pid? })

/-- SIGTERM to the process `pid` (through `sh`, whose `kill` is a builtin); a process that ended is no error. -/
def sigtermTo (pid : UInt32) : IO Unit :=
  discard <| (IO.Process.output { cmd := "sh", args := #["-c", s!"kill -TERM {pid} 2> /dev/null"] }).toBaseIO

/-- The build's process `pid` runs now; when SIGTERM came already, it is stopped at once. -/
def attach (mon : Monitor) (pid : UInt32) : IO Unit := do
  mon.setChild (some pid)
  if (← mon.state.get).signal?.isSome then sigtermTo pid

/-- SIGTERM stops the run: the build that runs is stopped (its supervisor kills what it started), the record says so,
and the run then ends at its next build or stage, putting the sources back on the way. -/
def terminate (mon : Monitor) (signal : String) : IO Unit := do
  let st ← mon.state.modifyGet fun st => ({ st with signal? := some signal }, { st with signal? := some signal })
  if let some pid := st.child? then sigtermTo pid
  mon.locked do
    mon.emitLocked s!"{signal} in stage {st.stage} at {← mon.elapsed} ms: stopping the build, then putting the \
      sources back"
    mon.writeLocked (incomplete s!"stopped by {signal} in stage {st.stage}; the sources are being put back")

/-- Throws when the run was stopped, after the build that ran then. -/
def checkSignal (mon : Monitor) : IO Unit := do
  let st ← mon.state.get
  if let some s := st.signal? then throw <| IO.userError s!"stopped by {s} in stage {st.stage}"

/-- The ticker and the SIGTERM handler stop (after a run's end, so that nothing keeps the process). -/
def close (mon : Monitor) : IO Unit := do
  mon.running.set false
  mon.sigterm.stop

/-- The seal: the end line, then the record `body`, which names the log with that line; the ticker and the SIGTERM
handler stop. -/
def finish (mon : Monitor) (status : String) (reason? : Option String) (body : Array (String × Json)) : IO Unit := do
  mon.close
  mon.locked do
    let st ← mon.state.get
    mon.emitLocked s!"end: {status} in stage {st.stage} at {← mon.elapsed} ms\
      {reason?.elim "" (": " ++ ·)}"
    mon.writeLocked body

/-- A monitor for the record `out?` and the log `log?` (created, or emptied), with its ticker (a memory line every
`seconds`) and its SIGTERM handler. -/
def start (out? log? : Option FilePath) (seconds : Nat) : IO Monitor := do
  let log? ← log?.mapM fun p => do
    if let some d := p.parent then IO.FS.createDirAll d
    return (p, ← IO.FS.Handle.mk p .write)
  let sigterm ← Std.Internal.UV.Signal.mk 15 false
  let t0 ← IO.monoMsNow
  let lock ← Std.BaseMutex.new
  let state ← IO.mkRef ({} : RunState)
  let lines ← IO.mkRef 0
  let running ← IO.mkRef true
  let mon : Monitor := { t0, out?, log?, lock, state, lines, running, sigterm }
  discard <| IO.asTask (prio := .dedicated) do
    repeat
      for _ in [0:seconds] do
        IO.sleep 1000
        unless ← mon.running.get do return
      mon.memory
  let p ← sigterm.next
  discard <| IO.mapTask (t := p.result?) fun r => do
    if r.isSome && (← mon.running.get) then mon.terminate "SIGTERM"
  return mon

end Monitor

/-- `lake usage-imports verify` in the workspace `ws` (`INTERFACE.md`, section `verify`): exit 0 when every proposal
holds, 1 when one was dropped, 2 on bad evidence or arguments, a build without the proposals that fails, a proposal
that a build that does not repeat makes invalid, or a planted difference not seen. The sources are restored on every
exit. -/
def runVerify (ws : Workspace) (a : VerifyArgs) (mon : Monitor) : IO UInt32 := do
  let some manifestPath := a.manifest? | throw <| IO.userError "`verify` needs `--manifest <manifest.json>`"
  let some reportPath := a.report? | throw <| IO.userError "`verify` needs `--report <report.json>`"
  unless a.out?.isSome || a.coverage?.isSome do
    throw <| IO.userError "`verify` needs `--out <verify.json>`, or `--coverage <coverage.json>`"
  -- `--roots`: the builds are the roots' closure, and CI's graphs say which importers it must hold
  let roots? : Option Roots ← match a.roots? with
    | none => do
      unless a.rootsGraphs.isEmpty do throw <| IO.userError "`--roots-graph` needs `--roots <roots.txt>`"
      pure none
    | some path => do
      unless a.scope.isEmpty && a.targets.isEmpty do
        throw <| IO.userError "`--roots` excludes `--scope` and target arguments: the roots are every build's targets"
      if a.coverage?.isSome then throw <| IO.userError "`--roots` excludes `--coverage`"
      if a.rootsGraphs.isEmpty then
        throw <| IO.userError "`--roots` needs `--roots-graph <graph.json>`, CI's graph whose importers it must cover"
      let (digest, specs, names) ← readRoots path
      let graphs ← a.rootsGraphs.mapM readCiGraph
      -- Before any build: each root a module of the workspace by the lookup `lake build +M` uses (an executable's
      -- root, or a module no glob reaches, is one), and held by a CI graph (a graph that does not hold the roots is
      -- not CI's graph of them, and would check nothing)
      let modules ← names.mapM fun m => do
        let some mod := ws.findTargetModule? m
          | throw <| IO.userError s!"the `--roots` file {path} names {m}, which is not a module of the workspace"
        unless graphs.any (·.holds m) do
          throw <| IO.userError s!"the `--roots` file {path} names {m}, which no --roots-graph holds: the graphs are \
            not CI's graphs of these roots"
        pure mod
      pure (some { path, digest, specs, names, modules, graphs })
  mon.stage "graph"
  -- The manifest's modules, which the build graph takes besides those the libraries and executables give
  let manifestBytes ← IO.FS.readBinFile manifestPath
  let entries ← IO.ofExcept <| modulesOf "manifest" manifestPath (← readJsonFile "manifest" manifestPath)
  let mut manifestNames : Array Name := #[]
  for e in entries do
    let name ← IO.ofExcept <| (field e "name").bind nameOfJson
    match (e.getObjValD "kind").getStr? with
    | .ok "module" => manifestNames := manifestNames.push name
    | _ => pure ()
  -- The workspace's build graph, from the sources as they are before any edit: every module a build reaches
  let lake ← IO.appPath
  -- Target specs for `lake build` name modules, packages and targets escaped (`Name.toString`), which Lake reads back
  -- exactly (`String.toName`); unescaped, a component such as `altr-juart` reads as no name at all
  let needSpec : NeedItem → String
    | .module m => s!"+{m}"
    | .package p => s!"@{p}"
    | .target p t => s!"@{p}/{t}"
  -- A source a build generates (a custom target's output) exists only after a build: the targets its library needs,
  -- which Lake builds before its modules, are built, and the graph read again
  let generate (missing : Array Module) : IO (Array String) := do
    let needs := missing.foldl (init := #[]) fun acc m =>
      m.lib.config.needs.foldl (init := acc) fun acc k =>
        (needItems m.lib.pkg.baseName k).foldl (init := acc) fun acc i =>
          let s := needSpec i
          if acc.contains s then acc else acc.push s
    if needs.isEmpty then
      throw <| IO.userError s!"no source of {(missing.map (·.name)).toList}, and their libraries need no target \
        that could generate one"
    let env := #[("LAKE_USAGE_CUTOFF", some "false"), ("LAKE_ARTIFACT_CACHE", some "false")]
    mon.stage "generated sources"
    let child ← IO.Process.spawn
      { cmd := lake.toString, args := #["build"] ++ needs, cwd := some ws.root.dir, env := env }
    mon.attach child.pid
    let rc ← child.wait
    mon.setChild none
    mon.checkSignal
    if rc != 0 then
      throw <| IO.userError s!"the build that generates the sources of {(missing.map (·.name)).toList} fails \
        (exit {rc})"
    return needs
  -- With `--roots`, only the missing sources in the roots' closure are generated, to a fixed point (a generated
  -- source's imports can bring more into the closure); one outside it keeps unknown imports (`unread`) and is never
  -- built. Without it, every missing source is generated once
  let (mods0, graph0, unread, plan) ← do
    -- The graph's seeds: the roots, or each `+M` of the scope (and of the targets that join it), found as `lake build
    -- +M` finds it, so that a module no glob reaches is in the graph its scope is resolved in
    let scopeSeeds : Array Module ← if a.scope.isEmpty then pure #[] else
      (a.scope ++ a.targets).filterMapM fun s => do
        match ← parseScopeSpec ws s with
        | .module m => pure (ws.findTargetModule? m)
        | _ => pure none
    let seeds := (roots?.map (·.modules)).getD scopeSeeds
    let (mods, graph, missing) ← buildGraph ws (manifestNames.qsort nameLt) seeds
    match roots? with
    | none =>
      let (mods, graph) ← if missing.isEmpty then pure (mods, graph) else do
        let needs ← generate missing
        let (mods, graph, missing) ← buildGraph ws (manifestNames.qsort nameLt) seeds
        unless missing.isEmpty do
          throw <| IO.userError s!"no source of {(missing.map (·.name)).toList}, even after a build of the targets \
            their libraries need ({needs.toList})"
        pure (mods, graph)
      -- The scope (`--scope`, with the targets given): every build and the build graph are its closure. Without it,
      -- the whole local graph of the workspace
      let plan ← if a.scope.isEmpty then pure Plan.whole else do
        let specs := a.scope ++ a.targets
        pure (Plan.scope specs (← resolveScope ws graph specs))
      pure (mods, graph, #[], plan)
    | some rr =>
      -- The roots seed the graph (Lake builds `+M` for any module it finds, whatever the globs reach); only the
      -- missing sources in the roots' closure are generated, to a fixed point, and the scope of the last graph is the
      -- run's
      let mut cur := (mods, graph, missing)
      let mut tried : Std.HashSet Name := {}
      let mut sc ← resolveScope ws cur.2.1 rr.specs
      repeat
        let inside := cur.2.2.filter (sc.modules.contains ·.name)
        if inside.isEmpty then break
        if let some m := inside.find? (tried.contains ·.name) then
          throw <| IO.userError s!"no source of {m.name}, even after a build of the targets its library needs"
        tried := inside.foldl (·.insert ·.name) tried
        discard <| generate inside
        cur ← buildGraph ws (manifestNames.qsort nameLt) rr.modules
        sc ← resolveScope ws cur.2.1 rr.specs
      -- Each graph must be CI's graph of this tree: its imports of every module it holds whose header the workspace
      -- read are that header's, among the workspace's modules (a stale row would decide stale importers)
      let unknown : Std.HashSet Name := cur.2.2.foldl (·.insert ·.name) {}
      let inWorkspace (xs : Array Name) : Array Name :=
        ((xs.filter cur.2.1.contains).foldl (init := ({} : Std.HashSet Name)) (·.insert ·)).toArray.qsort nameLt
      for g in rr.graphs do
        for (m, there) in g.imports.toArray.qsort (nameLt ·.1 ·.1) do
          unless cur.2.1.contains m && !unknown.contains m do continue
          let here := inWorkspace ((cur.2.1[m]?).getD #[])
          let there := inWorkspace there
          unless here == there do
            let says (xs : Array Name) := if xs.isEmpty then "nothing" else ", ".intercalate (xs.toList.map toString)
            throw <| IO.userError s!"the `--roots-graph` {g.path} is not CI's graph of this tree: {m} imports \
              {says there} there, and {says here} in its header"
      pure (cur.1, cur.2.1, cur.2.2.map (·.name), Plan.roots rr sc)
  let scope? := plan.scope?
  let mods := match scope? with
    | some sc => mods0.filter (sc.modules.contains ·.name)
    | none => mods0
  let graph : Std.HashMap Name (Array Name) := match scope? with
    | some sc => graph0.fold (init := {}) fun acc k v => if sc.modules.contains k then acc.insert k v else acc
    | none => graph0
  let importers := reverseIndex graph
  -- The whole graph's importers, which only `--scope`'s dependents outside the scope read (`--roots` reads the CI
  -- graphs' instead, `trackedImporters`)
  let importers0 : Std.HashMap Name (Array Name) := match plan with
    | .scope _ _ => reverseIndex graph0
    | _ => {}
  -- The edited modules and every module of the build graph whose closure holds one
  let coneOf (seeds : Array Name) : Std.HashSet Name := Id.run do
    let mut seen : Std.HashSet Name := seeds.foldl (·.insert ·) {}
    let mut todo := seeds
    while !todo.isEmpty do
      let m := todo.back!
      todo := todo.pop
      for i in (importers[m]?).getD #[] do
        unless seen.contains i do
          seen := seen.insert i
          todo := todo.push i
    return seen
  let closureOf (m : Name) : Std.HashSet Name := Id.run do
    let mut seen : Std.HashSet Name := {}
    let mut todo := (graph[m]?).getD #[]
    while !todo.isEmpty do
      let x := todo.back!
      todo := todo.pop
      unless seen.contains x do
        seen := seen.insert x
        todo := todo ++ (graph[x]?).getD #[]
    return seen
  -- The proposals of `among` whose cone holds module `m`: those that are `m` or in its closure
  let holding (m : Name) (among : Array Name) : Array Name :=
    let cl := closureOf m
    among.filter fun r => r == m || cl.contains r
  -- The report's proposals, one row per module: a second row's edit of the same source would replace the first's,
  -- and neither would be what a build verified
  let reportBytes ← IO.FS.readBinFile reportPath
  let rj ← readJsonFile "report" reportPath
  match (rj.getObjValD "status").getStr? with
  | .ok "clean" | .ok "findings" => pure ()
  | _ => throw <| IO.userError s!"the report {reportPath} is neither clean nor findings"
  let rows ← IO.ofExcept <| (modulesOf "report" reportPath rj).bind (·.mapM Proposal.ofJson)
  let mut rowNames : Std.HashSet Name := {}
  for r in rows do
    if rowNames.contains r.name then throw <| IO.userError s!"the report has two rows for {r.name}"
    rowNames := rowNames.insert r.name
  if let some p := a.plant? then
    unless rows.any (·.name == p) do throw <| IO.userError s!"`--plant` names {p}, which is not a row of the report"
  -- Each module of the graph, its source, and the files Lake builds for it
  let modOf : Std.HashMap Name Module := mods0.foldl (fun m x => m.insert x.name x) {}
  let srcOf (m : Name) : FilePath := ((modOf[m]?).map (·.leanFile)).getD ⟨""⟩
  let fileOf (m : Name) (k : String) : FilePath :=
    (((modOf[m]?).bind fun x => (moduleFiles x).find? (·.1 == k)).map (·.2.1)).getD ⟨""⟩
  let editedReport := (rows.filter fun r => !r.remove.isEmpty || r.replace.isSome || a.plant? == some r.name).map
    (·.name)
  for m in editedReport do
    unless modOf.contains m do throw <| IO.userError s!"the build graph has no module {m}, which the report edits"
  let custom : Array (Name × Name) := ws.facetConfigs.foldl (init := #[]) fun acc k cfg =>
    if initFacetConfigs.contains k || !cfg.buildable then acc else acc.push (cfg.kind, dropNamePrefix k cfg.kind)
  -- Every path `verify` compares, reads back or writes in its output, in one form (`canonPath`): the workspace's root,
  -- each edited source, and every file a snapshot names
  let canonCache ← IO.mkRef ({} : Std.HashMap String String)
  let canon := canonPath canonCache
  let root ← canon ws.root.dir
  let rootDir : FilePath := ⟨root⟩
  -- Why a source in the workspace (its canonical path) is not the repository's, so that no round may edit it: a
  -- target's output under a `.lake` directory (the inputs leave `.lake` out too), or a dependency's checkout
  let foreignSource? (c : String) : Option String := Id.run do
    unless c.startsWith (root ++ "/") do return none
    let rel := (c.drop (root.length + 1)).copy
    let parts := rel.splitOn "/"
    if parts.take 2 == [".lake", "packages"] then
      return some s!"its source {rel} is a dependency's checkout (.lake/packages): an edit there is not this \
        repository's"
    if parts.contains ".lake" then
      return some s!"its source {rel} is generated (under .lake): an edit there would not reach a checkout, and its \
        generator writes it again"
    return none
  -- `--coverage`: what a run scoped to each library could verify, and nothing built; a proposal no round may edit is
  -- named apart, as it is never verifiable
  if let some covPath := a.coverage? then
    let foreign ← editedReport.filterM fun m => return (foreignSource? (← canon (srcOf m))).isSome
    let cov ← coverage ws graph0 (editedReport.filter (!foreign.contains ·)) custom
      (if a.scope.isEmpty then #[] else a.scope ++ a.targets)
    IO.FS.writeFile covPath ((cov.setObjVal! "notEditable" (namesJson foreign)).compress ++ "\n")
    if let .ok (.arr rs) := cov.getObjVal? "rows" then
      for r in rs do
        let get (k : String) : String := (r.getObjValD k).compress
        IO.println s!"usage-imports verify: coverage {get "scope"}: {get "modules"} modules, cone {get "cone"}, \
          {get "inside"} proposals inside, blocked by {get "blocked"}, {get "opaqueOutside"} opaque outside; \
          verifiable {get "verifiable"}, {get "verifiableIfLibByImportOnly"} if a library counted only by import"
    mon.finish "coverage" none #[]
    return 0
  -- In a scoped run, a proposal whose module has any dependent outside the scope is `unverified`, never verified:
  -- the scope's builds do not build or compare that dependent
  let mut scopeOut : Std.HashMap Name String := {}
  let mut scopeOutJson : Array Json := #[]
  let mut scopeTraceJson : Json := .null
  -- With `--roots`, an importer outside the roots' closure is not built and is listed (`roots.outside`); a proposal is
  -- `unverified` only when its module is outside the closure, or when a CI graph names an importer of it outside
  let mut rootsOutJson : Array Json := #[]
  let mut rootsOpaque : Std.HashMap String Nat := {}
  if let .roots rr sc := plan then
    -- A root is a module, never a library build, so no library counts as an importer outside the closure: its
    -- modules that import `e` are listed themselves, and a module's own library would list every edited module
    for d in opaqueDependents ws sc custom do
      rootsOpaque := rootsOpaque.insert d.kind ((rootsOpaque[d.kind]?).getD 0 + 1)
    -- The importers that count, found in one pass over each graph (`trackedImporters`), not by a walk up from each
    -- edited module: in the workspace's graph, its modules outside the closure and the executables' roots (what
    -- `outsideDependents` reads of `ups`); in each CI graph, its modules outside the closure
    let noNames : Array Name := #[]
    let exeRoots := ws.packages.foldl (init := noNames) fun acc pkg =>
      pkg.leanExes.foldl (fun acc exe => acc.push exe.root.name) acc
    let wsTracked := (graph0.fold (init := noNames) fun acc k _ =>
      if sc.modules.contains k then acc else acc.push k) ++ exeRoots.filter (sc.modules.contains ·)
    let wsUps := trackedImporters graph0 wsTracked
    let ciUps : Array (FilePath × Array Name × Std.HashMap Name Bits) := rr.graphs.map fun g =>
      let tracked := g.imports.fold (init := noNames) fun acc k _ =>
        if sc.modules.contains k then acc else acc.push k
      (g.path, tracked, trackedImporters g.imports tracked)
    for e in editedReport do
      let ups : Std.HashSet Name := match wsUps[e]? with
        | some s => s.namesIn wsTracked
        | none => {}
      -- A generated module no root reaches has unknown imports, so it may import `e`: it counts as outside (`unread`)
      let unreadOut := if sc.modules.contains e then unread.filter (!sc.modules.contains ·) else #[]
      let unreadDep (m : Name) : Dependent :=
        { kind := "module", display := s!"{m} (generated, its imports unknown)",
          id := [("module", nameJson m), ("unread", .bool true)] }
      let deps : Array Dependent :=
        (if sc.modules.contains e then outsideDependents ws sc #[] #[] {} e ups else #[]) ++ unreadOut.map unreadDep
      let held := rr.graphs.any (·.holds e)
      let mut ciOut : Array (Name × FilePath) := #[]
      let mut ciSeen : Std.HashSet Name := {}
      for (path, tracked, gUps) in ciUps do
        let found : Std.HashSet Name := match gUps[e]? with
          | some s => s.namesIn tracked
          | none => {}
        for m in found.toArray.qsort nameLt do
          unless ciSeen.contains m do
            ciSeen := ciSeen.insert m
            ciOut := ciOut.push (m, path)
      if !sc.modules.contains e then
        scopeOut := scopeOut.insert e s!"the roots' closure does not hold {e}, so no build of the roots builds it"
      else if !held then
        scopeOut := scopeOut.insert e s!"no CI graph holds {e}, so the importers CI builds of it are unknown"
      else if let some (m, g) := ciOut[0]? then
        scopeOut := scopeOut.insert e s!"the CI importer {m} ({g}) is outside the roots' closure ({ciOut.size} CI \
          importers outside it)"
      if deps.isEmpty && ciOut.isEmpty && sc.modules.contains e && held then continue
      let kinds := deps.foldl (init := ({} : Std.HashMap String Nat)) fun acc d =>
        acc.insert d.kind ((acc[d.kind]?).getD 0 + 1)
      rootsOutJson := rootsOutJson.push <| Json.mkObj [("name", nameJson e),
        ("inClosure", .bool (sc.modules.contains e)), ("inGraphs", .bool held), ("count", toJson deps.size),
        ("unread", .arr (unreadOut.map nameJson)),
        ("first", match deps[0]? with
          | some d => Json.mkObj (("kind", .str d.kind) :: d.id)
          | none => .null),
        ("kinds", Json.mkObj ((kinds.toArray.qsort (·.1 < ·.1)).toList.map fun (k, c) => (k, toJson c))),
        ("ci", toJson ciOut.size),
        ("ciFirst", match ciOut[0]? with
          | some (m, g) => Json.mkObj [("module", nameJson m), ("graph", .str g.toString)]
          | none => .null)]
    mon.emit s!"roots: {rr.names.size} roots, a closure of {sc.modules.size} modules; {rootsOutJson.size} of \
      {editedReport.size} edited modules have importers outside it, {scopeOut.size} unverified for CI importers \
      outside it or for being outside it themselves"
  if let .scope _ sc := plan then
    let mut libMods : Array (Name × Name × Array Name) := #[]
    for pkg in ws.packages do
      for lib in pkg.leanLibs do
        libMods := libMods.push (pkg.baseName, lib.name, (← lib.getModuleArray).map (·.name))
    -- The trace of each opaque dependent: one build of it alone, with `LAKE_FETCH_TRACE` (`Lake.traceModuleFetch`),
    -- which records each module whose outputs it fetched. Cached by the workspace's commit and the digest of its
    -- configuration file, in a clean checkout only; a build that fails, or a trace with a name that does not read
    -- back, leaves the dependent untraced. Each name is a JSON array of its components, so that it reads back exactly
    mon.stage "traces"
    let opaques := opaqueDependents ws sc custom
    let repo : GitRepo := ⟨ws.root.dir⟩
    let commit? ← repo.getHeadRevision?
    let clean ← if commit?.isSome then (!·) <$> repo.hasDiff else pure false
    let cfgDigest := fileDigestOf (← IO.FS.readBinFile ws.root.configFile)
    let cacheFile? : Option FilePath := if clean then
        commit?.map fun c =>
          ws.lakeDir / "usage-imports" / "fetch-trace" / s!"{c}-{(cfgDigest.take 16).copy}.v2.json"
      else none
    -- The cache, version 2: `{"version": 2, "traces": {spec: {"modules": [names]} | {"error": why}}}`
    let mut cached : Std.HashMap String Json := {}
    if let some f := cacheFile? then
      if ← f.pathExists then
        if let .ok j := Json.parse (← IO.FS.readFile f) then
          if j.getObjValD "version" == toJson 2 then
            if let .ok (.obj kvs) := j.getObjVal? "traces" then
              cached := kvs.foldl (init := cached) fun acc k v => acc.insert k v
    let readTrace (j : Json) : Except String (Array Name) :=
      match j.getObjVal? "modules" with
      | .ok ms => match namesOfJson ms with
        | .ok ns => if ns.any (·.isAnonymous) then .error "its trace held an empty name" else .ok ns
        | .error _ => .error "its trace held a name it cannot read"
      | .error _ => .error (((j.getObjValD "error").getStr?).toOption.getD "its trace is not a trace")
    let traceDir ← IO.FS.createTempDir
    let mut traced : Std.HashMap String (Except String (Std.HashSet Name)) := {}
    let mut traceJson : Array Json := #[]
    let mut toCache : Array (String × Json) := #[]
    for h : i in [0:opaques.size] do
      let d := opaques[i]
      let spec := d.spec
      let (result, wasCached) ← match cached[spec]? with
        | some r => pure (r, true)
        | none => do
          let file := traceDir / s!"{i}.txt"
          IO.FS.writeFile file ""
          let env := #[("LAKE_FETCH_TRACE", some file.toString), ("LAKE_USAGE_CUTOFF", some "false"),
            ("LAKE_ARTIFACT_CACHE", some "false")]
          let child ← IO.Process.spawn
            { cmd := lake.toString, args := #["build", spec], cwd := some ws.root.dir, env := env,
              stdout := .null, stderr := .null }
          mon.attach child.pid
          let rc ← child.wait
          mon.setChild none
          mon.checkSignal
          if rc != 0 then pure (Json.mkObj [("error", .str "its build failed")], false) else
          let lines := ((← IO.FS.readFile file).splitOn "\n").filter (!·.isEmpty)
          let mut names : Array Json := #[]
          let mut bad := false
          for l in lines do
            match Json.parse l with
            | .ok j => names := names.push j
            | .error _ => bad := true
          if bad then pure (Json.mkObj [("error", .str "its trace held a line it cannot read")], false) else
          -- each name once, in a stable order
          let mut seen : Std.HashSet String := {}
          let mut uniq : Array Json := #[]
          for j in names do
            let key := j.compress
            unless seen.contains key do
              seen := seen.insert key
              uniq := uniq.push j
          pure (Json.mkObj [("modules", .arr (uniq.qsort fun a b => a.compress < b.compress))], false)
      toCache := toCache.push (spec, result)
      match readTrace result with
      | .ok ns =>
        let mods := ns.foldl (init := ({} : Std.HashSet Name)) (·.insert ·)
        traced := traced.insert spec (.ok mods)
        traceJson := traceJson.push <| Json.mkObj ([("kind", .str d.kind)] ++ d.id ++ [("spec", .str spec),
          ("modules", toJson mods.size), ("error", .null), ("cached", .bool wasCached)])
      | .error why =>
        traced := traced.insert spec (.error why)
        traceJson := traceJson.push <| Json.mkObj ([("kind", .str d.kind)] ++ d.id ++ [("spec", .str spec),
          ("modules", .null), ("error", .str why), ("cached", .bool wasCached)])
    IO.FS.removeDirAll traceDir
    if let some f := cacheFile? then
      if let some d := f.parent then IO.FS.createDirAll d
      IO.FS.writeFile f (Json.mkObj [("version", toJson 2), ("traces", Json.mkObj toCache.toList)]).compress
    scopeTraceJson := .arr traceJson
    mon.emit s!"traces: {opaques.size} opaque dependents outside the scope, \
      {(traced.toArray.filter fun (_, r) => r matches .ok _).size} traced, \
      {(traced.toArray.filter fun (_, r) => r matches .error _).size} untraced"
    for e in editedReport do
      if !sc.modules.contains e then
        scopeOut := scopeOut.insert e s!"the scope does not hold {e}, so no build of the scope builds it"
        scopeOutJson := scopeOutJson.push <| Json.mkObj [("name", nameJson e), ("count", toJson 0),
          ("first", .null), ("kinds", Json.mkObj [])]
        continue
      let ups := importersUp importers0 e
      let deps := outsideDependents ws sc libMods opaques traced e ups
      if let some first := deps[0]? then
        scopeOut := scopeOut.insert e s!"the {first.kind} {first.display}, outside the scope, depends on it \
          ({deps.size} dependents outside the scope)"
        let kinds := deps.foldl (init := ({} : Std.HashMap String Nat)) fun acc d =>
          acc.insert d.kind ((acc[d.kind]?).getD 0 + 1)
        scopeOutJson := scopeOutJson.push <| Json.mkObj [("name", nameJson e), ("count", toJson deps.size),
          ("first", Json.mkObj (("kind", .str first.kind) :: first.id)),
          ("kinds", Json.mkObj ((kinds.toArray.qsort (·.1 < ·.1)).toList.map fun (k, c) => (k, toJson c)))]
  -- The sources a round may edit, decided once (`INTERFACE.md`, section `verify`, step 6). A proposal the scope or the
  -- roots do not cover (`scopeOut`), or whose source is not the repository's (`sourceOut`, `foreignSource?`), is
  -- `unverified` and never edited. An edited source outside the workspace, or with another name, refuses the run; so
  -- does `--plant` on a module no round may edit
  let mut sourceOut : Std.HashMap Name String := {}
  let mut srcCanon : Std.HashMap Name String := {}
  for m in editedReport do
    if scopeOut.contains m then continue
    let c ← canon (srcOf m)
    unless c.startsWith (root ++ "/") do
      throw <| IO.userError s!"the source {srcOf m} of {m}, which the report edits, is {c}, outside the workspace \
        {root}, whose files are all that `verify` compares"
    match foreignSource? c with
    | some why => sourceOut := sourceOut.insert m why
    | none => srcCanon := srcCanon.insert m c
  let editedAll := editedReport.filter srcCanon.contains
  -- A source a proposal edits must be one file under one name: a checkout has a file for each name, so edits that a
  -- shared file merges would certify a tree that nobody gets
  let srcs := mods.map (·.leanFile)
  let statDir ← IO.FS.createTempDir
  let stats ← try statFiles srcs (statDir / "sources.txt") finally IO.FS.removeDirAll statDir
  let mut byInode : Std.HashMap (Nat × Nat) (Array FilePath) := {}
  let mut statOf : Std.HashMap String (Nat × Nat × Nat) := {}
  for (p, (d, i, n)) in srcs.zip stats do
    byInode := byInode.insert (d, i) (((byInode[(d, i)]?).getD #[]).push p)
    statOf := statOf.insert p.toString (d, i, n)
  for m in editedAll do
    let p := srcOf m
    let some (d, i, n) := statOf[p.toString]? | throw <| IO.userError s!"no source of {m} to stat"
    let others := ((byInode[(d, i)]?).getD #[]).filter (· != p)
    if n > 1 || !others.isEmpty then
      throw <| IO.userError s!"the source {p} of {m}, which a proposal edits, has another name ({n} links\
        {if others.isEmpty then "" else s!", the sources {others.toList}"}): a checkout has a file for each name, so \
        `verify` would certify a tree that nobody gets"
  if let some p := a.plant? then
    if let some reason := scopeOut[p]? <|> sourceOut[p]? then
      throw <| IO.userError s!"`--plant` names {p}, which `verify` cannot edit: {reason}"
  -- The scope's summary counts what the scope does not cover, not the sources no round may edit
  if let .scope _ sc := plan then
    mon.emit s!"scope: {sc.modules.size} modules, {sc.targets.size} targets; \
      {scopeOut.size} of {editedReport.size} edited modules unverified, as they have dependents outside it"
  let canonSrc (m : Name) : String := (srcCanon[m]?).getD ""
  let unionCone := coneOf editedAll
  let cone := mods.filter (unionCone.contains ·.name)
  -- What every build builds: the targets named; without a scope, every target the root package declares and each
  -- custom facet of them; with one, the scope's specs, each custom facet of the scope's targets of its kind and of the
  -- packages in the scope whole; the custom module facets of the cone's modules; and the cone's modules that no
  -- module of the cone imports, so that every importer of an edited module the build graph holds is built and
  -- compared, whichever library or executable reaches it
  let str (n : Name) : String := toString n
  let mut specs : Array String := match plan with
    | .whole => a.targets ++ ws.root.targetDecls.map fun d => s!"@/{str d.name}"
    | .scope specs _ => specs
    | .roots rr _ => rr.specs
  for (kind, facet) in custom do
    let f := str facet
    if kind == Module.facetKind then
      for m in cone do specs := specs.push s!"+{m.name}:{f}"
    else match scope? with
      | none =>
        if kind == Package.facetKind then specs := specs.push s!"@:{f}"
        else
          for d in ws.root.targetDecls do
            if d.kind == kind then specs := specs.push s!"@/{str d.name}:{f}"
      | some sc =>
        if kind == Package.facetKind then
          for p in sc.packages do specs := specs.push s!"@{str p}:{f}"
        else
          for pkg in ws.packages do
            for d in pkg.targetDecls do
              if d.kind == kind && sc.targets.contains (pkg.baseName, d.name) then
                specs := specs.push s!"@{str pkg.baseName}/{str d.name}:{f}"
  for m in cone do
    unless ((importers[m.name]?).getD #[]).any unionCone.contains do specs := specs.push s!"+{m.name}"
  let mut originals : Std.HashMap Name ByteArray := {}
  for m in editedAll do originals := originals.insert m (← IO.FS.readBinFile (srcOf m))
  -- What the verification is of, for a pull request of a cut to cite: the workspace's commit, whether its tracked
  -- files differed from it when `verify` began, and the digests of the toolchain that builds what it compares
  let repo : GitRepo := ⟨ws.root.dir⟩
  let commit? ← repo.getHeadRevision?
  let dirty ← if commit?.isSome then repo.hasDiff else pure false
  let install := ws.lakeEnv.lean
  let mut toolchainFiles : Array (String × String) := #[]
  for p in #[install.lean, lake] do
    if ← p.pathExists then toolchainFiles := toolchainFiles.push (p.toString, fileDigestOf (← IO.FS.readBinFile p))
  if ← install.leanLibDir.isDir then
    for e in ← install.leanLibDir.readDir do
      if e.fileName.startsWith "libleanshared" then
        toolchainFiles := toolchainFiles.push (e.path.toString, fileDigestOf (← IO.FS.readBinFile e.path))
  let sourceJson := Json.mkObj [("dir", .str root),
    ("commit", commit?.elim .null .str), ("dirty", .bool dirty)]
  let toolchainJson := Json.mkObj [("githash", .str Lean.githash), ("sysroot", .str install.sysroot.toString),
    ("files", .arr <| toolchainFiles.map fun (p, d) => Json.mkObj [("path", .str p), ("digest", .str d)])]
  let tmp ← IO.FS.createTempDir
  -- The environment the builds run in: this process's variables, each by the digest of its value; those Lake gives
  -- the processes it starts; and those `verify` sets for its builds: no usage cutoff, no artifact cache, and where
  -- Lake records each compile's environment
  let envDir := tmp / "compile-env"
  let buildEnv : Array (String × Option String) :=
    #[("LAKE_USAGE_CUTOFF", some "false"), ("LAKE_ARTIFACT_CACHE", some "false"),
      ("LAKE_COMPILE_ENV_DIR", some envDir.toString)]
  let varsJson (vs : Array (String × Option String)) : Json :=
    .arr <| vs.map fun (k, v) => Json.mkObj [("name", .str k), ("value", v.elim .null .str)]
  let envJson := Json.mkObj [
    ("inherited", .arr <| (← processEnv).map fun (k, v) =>
      Json.mkObj [("name", .str k), ("digest", .str (fileDigestOf v))]),
    ("lake", varsJson ws.augmentedEnvVars), ("build", varsJson buildEnv)]
  -- The inputs: the manifest, the report, and every file of the workspace outside `.git`, `.jj` and `.lake`
  let fileJson (p d : String) : Json := Json.mkObj [("path", .str p), ("digest", .str d)]
  let mut inputFiles : Array (String × String) := #[]
  -- `verify`'s own record and log (and the record's partial copy, renamed into place) change during the run, so they
  -- are neither inputs nor compared
  let own : Std.HashSet String ← (#[a.out?, a.out?.map (⟨·.toString ++ ".partial"⟩), a.log?].filterMap id).foldlM
    (init := {}) fun s p => return s.insert (← canon p)
  mon.stage "inputs"
  for p in ← walkFiles rootDir (fun n => n == ".git" || n == ".jj" || n == ".lake") do
    if own.contains (normPath p) then continue
    inputFiles := inputFiles.push (relTo root (normPath p), fileDigestOf (← IO.FS.readBinFile p))
  let inputsJson := Json.mkObj [
    ("manifest", fileJson manifestPath.toString (fileDigestOf manifestBytes)),
    ("report", fileJson reportPath.toString (fileDigestOf reportBytes)),
    ("files", .arr <| (inputFiles.qsort (·.1 < ·.1)).map fun (p, d) => fileJson p d)]
  -- One build of `targets`, the modules of `clear` deleted first, with `buildEnv`, under `containScript`: a build that
  -- leaves a process running is refused, as that process could change the workspace after `verify` reads it. `build`
  -- is of `specs`, the cone's modules deleted first
  let leftFile := tmp / "left.txt"
  let buildOf (clear : Array Module) (targets : Array String) : IO UInt32 := do
    for m in clear do
      removeFileIfExists m.traceFile
      m.clearOutputArtifacts
      m.clearOutputHashes
    if ← envDir.isDir then IO.FS.removeDirAll envDir
    removeFileIfExists leftFile
    let args := #["-c", containScript, leftFile.toString, lake.toString, "build"] ++ targets
    let spawn := IO.Process.spawn { cmd := "python3", args := args, cwd := some ws.root.dir, env := buildEnv }
    let child ← match ← spawn.toBaseIO with
      | .ok c => pure c
      | .error e => throw <| IO.userError s!"cannot run the build under python3, which contains it: {e}"
    mon.attach child.pid
    let rc ← child.wait
    mon.setChild none
    mon.checkSignal
    let left ← if ← leftFile.pathExists then IO.FS.readFile leftFile else pure ""
    if left.startsWith "unsupported" then
      throw <| IO.userError s!"no process containment for the build ({left.trimAscii.copy}): `verify` needs python3 \
        on Linux, with PR_SET_CHILD_SUBREAPER"
    if !(← leftFile.pathExists) then
      throw <| IO.userError s!"the build's supervisor exited {rc} and reported nothing: no process containment"
    unless left.trimAscii.isEmpty do
      throw <| IO.userError s!"the build ended with processes left running, which could change the workspace after \
        `verify` reads it (they were killed): \
        {", ".intercalate ((left.trimAscii.copy.splitOn "\n").map (·.trimAscii.copy))}"
    return rc
  let build : IO UInt32 := buildOf cone specs
  -- The sources with the plain removals of `plain` and, on top of them, the replacements of `repl`, each read back:
  -- what is certified is what the file holds, not what was written to it
  let readBack (expected : Std.HashMap Name ByteArray) (when : String) : IO Unit := do
    for (m, bytes) in expected do
      let back ← IO.FS.readBinFile ⟨canonSrc m⟩
      unless back == bytes do
        throw <| IO.userError s!"the source {canonSrc m} {when} is not the edit `verify` wrote to it: it reads \
          {fileDigestOf back}, the edit is {fileDigestOf bytes}"
  let writeSources (plain repl : Array Name) : IO (Std.HashMap Name ByteArray) := do
    let mut wrote : Std.HashMap Name ByteArray := {}
    for r in rows do
      let some orig := originals[r.name]? | continue
      let doPlain := plain.contains r.name
      let doRepl := repl.contains r.name
      let bytes ← if !doPlain && !doRepl then pure orig else do
        let (dropped, adds) := if doRepl then r.replace.getD (#[], #[]) else (#[], #[])
        editSource (srcOf r.name) orig ((if doPlain then r.remove else #[]) ++ dropped) adds
          (doPlain && a.plant? == some r.name)
      IO.FS.writeBinFile (srcOf r.name) bytes
      wrote := wrote.insert r.name bytes
    readBack wrote "after `verify` wrote every source"
    return wrote
  let restore : IO Unit := do
    for (m, bytes) in originals do IO.FS.writeBinFile (srcOf m) bytes
  -- Every edited source as the snapshot after a build reads it must be what `verify` wrote before that build
  let checkSources (snap : Snapshot) (expected : Std.HashMap Name ByteArray) : IO Unit := do
    for (m, bytes) in expected do
      let d := (snap.digests[canonSrc m]?).getD "absent"
      unless d == fileDigestOf bytes do
        throw <| IO.userError s!"the source {canonSrc m} after the build is not the edit `verify` wrote to it: it \
          reads {d}, the edit is {fileDigestOf bytes}"
  -- Each compile's environment, by module, from Lake's records of the last build
  let srcPathOf : Std.HashMap String Name ←
    mods.foldlM (init := {}) fun s m => return s.insert (← canon m.leanFile) m.name
  let moduleEnvs : IO (Std.HashMap Name (Array (String × String))) := do
    return (← compileEnvs canon envDir).fold (init := {}) fun acc p vars =>
      match srcPathOf[p]? with
      | some m => acc.insert m vars
      | none => acc
  -- The first variable in which a compile of `now` differs from the baseline's compile of the same module
  let envDiff (base now : Std.HashMap Name (Array (String × String))) : Option (Name × String) := Id.run do
    for (m, vars) in now do
      let some bvars := base[m]? | continue
      for (k, d) in vars do
        unless bvars.contains (k, d) do return some (m, k)
      for (k, d) in bvars do
        unless vars.contains (k, d) do return some (m, k)
    return none
  let checkEnv (base : Std.HashMap Name (Array (String × String))) (when : String) : IO Unit := do
    if let some (m, k) := envDiff base (← moduleEnvs) then
      throw <| IO.userError s!"the compile of {m} in {when} ran in another environment than in the baseline: \
        the variable {k} differs"
  let owners0 ← Owners.of canon ws mods
  -- A library's binary links the objects of its modules and of the root package's modules they import (Lake's
  -- `recCollectLocalModules`): each of those owns it
  let rootMods : Std.HashSet Name :=
    mods.foldl (fun s m => if m.pkg.baseName == ws.root.baseName then s.insert m.name else s) {}
  let linked (roots : Array Name) : Array Name := Id.run do
    let mut seen : Std.HashSet Name := roots.foldl (·.insert ·) {}
    let mut todo := roots
    while !todo.isEmpty do
      let m := todo.back!
      todo := todo.pop
      for i in (graph[m]?).getD #[] do
        unless seen.contains i do
          seen := seen.insert i
          todo := todo.push i
    return seen.toArray.filter rootMods.contains
  let owners := { owners0 with skipped := own.fold (·.insert ·) owners0.skipped,
                               libs := owners0.libs.map fun _ roots => linked roots }
  let ignore : Std.HashSet String := editedAll.foldl (fun s m => s.insert (canonSrc m)) {}
  let ownedPath (m : Name) (k : String) : String :=
    ((((owners.byModule[m]?).getD #[]).find? (·.1 == k)).map (·.2.1)).getD ""
  let sameHeader (m : Name) (k : String) : IO Bool := sameButHeader m k (tmp / "base" / s!"{m}.{k}") (fileOf m k) tmp
  let noHeader (_ : Name) (_ : String) : IO Bool := pure false
  -- Each row's removed imports, of its plain removals and of its replacement; the rows with plain removals (or the
  -- planted module, edited in the plain removals' phase), and those with a replacement
  let removedOf : Std.HashMap Name (Array Name) := rows.foldl (init := {}) fun acc r =>
    acc.insert r.name (r.remove ++ ((r.replace.map (·.1)).getD #[]))
  let plainRows : Std.HashSet Name := rows.foldl (init := {}) fun s r =>
    if !r.remove.isEmpty || a.plant? == some r.name then s.insert r.name else s
  let replRows : Std.HashSet Name := rows.foldl (init := {}) fun s r => if r.replace.isSome then s.insert r.name else s
  let hasPlain (r : Name) : Bool := plainRows.contains r
  let hasRepl (r : Name) : Bool := replRows.contains r
  -- Of the modules that differ, those none of whose closure differs: each blames itself, when it is one of the
  -- candidates, else the candidates of its closure; a module outside the build graph blames none. A module that a
  -- build exiting 0 (`built`) left without its `.olean` (`missing`) was not built at all: an edit took it out of what
  -- the build reaches, so it blames the candidates one of whose removed imports is it, or imports it and is itself not
  -- built in that round: the edits that cut that reach (as an umbrella's import that is the only path from the
  -- build's roots to a module). A removed import still built took nothing out of the build
  let blame (differ : Array (Name × Array String)) (candidates : Array Name) (built : Bool) :
      Array (Name × Array String × Array Name) :=
    let differing := differ.map (·.1)
    let unbuilt : Std.HashSet Name :=
      differ.foldl (fun s (e, eks) => if eks.contains "missing" then s.insert e else s) {}
    differ.map fun (d, ks) =>
      let cut := if built && ks.contains "missing" then
          let ups := importersUp importers d
          candidates.filter fun r =>
            ((removedOf[r]?).getD #[]).any fun y => y == d || (ups.contains y && unbuilt.contains y)
        else #[]
      if !cut.isEmpty then (d, ks, cut)
      else if !graph.contains d then (d, ks, #[])
      else
        let cl := closureOf d
        if differing.any fun e => e != d && cl.contains e then (d, ks, #[])
        else if candidates.contains d then (d, ks, #[d])
        else (d, ks, candidates.filter cl.contains)
  let mut rounds : Array Round := #[]
  -- The state of each proposal that is not verified, `dropped` or `invalid`, with the reason: its plain removals,
  -- and its replacement
  let mut plainState : Std.HashMap Name (String × String) := {}
  let mut replState : Std.HashMap Name (String × String) := {}
  for (e, reason) in scopeOut.toArray ++ sourceOut.toArray do
    plainState := markAll plainState #[e] "unverified" reason
    replState := markAll replState #[e] "unverified" reason
  -- What differed between two builds of the same sources, where; each module's outputs that differed, by kind
  -- (`Diff`), which later comparisons except, and each other file
  let mut nondet : Array Json := #[]
  let mut nondetOutputs : Std.HashSet (Name × String) := {}
  let mut nondetFiles : Std.HashSet String := {}
  -- Of each module output seen to differ between two builds of the original sources (the baseline's, a restored
  -- build), every digest those builds gave it, by its path: a round's value among them is not the round's edit's
  let mut origDigests : Std.HashMap String (Array String) := {}
  let kindPath (m : Name) (k : String) : Option String :=
    (((owners.byModule[m]?).getD #[]).find? (·.1 == k)).map (·.2.1)
  let mut detBuild : UInt32 := 0
  let mut baseJson := Json.null
  let mut plantSeen : Option (Array String) := none
  -- The sources of the edited modules in the last round whose builds held: what the verified rows certify
  let mut lastPass : Std.HashMap Name ByteArray := {}
  let mut errors : Array Problem := #[]
  let mut compileEnvJson := Json.null
  -- An action, and the milliseconds it took: each build's and each snapshot's, which the verification records
  let timed {α : Type} (act : IO α) : IO (α × Nat) := do
    let t ← IO.monoMsNow
    let x ← act
    return (x, (← IO.monoMsNow) - t)
  let msJson (builds snaps : Array Nat) : Json := Json.mkObj [("build", toJson builds), ("snapshot", toJson snaps)]
  -- Each build reported as it ends, on the standard error and the log, so that a long run shows how far it is
  let progress := mon.emit
  -- Each round's brief record, as soon as it ends: what differed and what it blamed, readable while the run goes on
  let roundLine (n : Nat) (r : Round) : IO Unit := progress s!"round {n} record: {(r.brief n).compress}"
  try
    restore
    mon.stage "baseline build 1"
    let (rc0, b0) ← timed build
    if rc0 != 0 then throw <| IO.userError s!"the build without the proposals fails (exit {rc0})"
    let baseEnvs ← moduleEnvs
    for m in cone do
      unless baseEnvs.contains m.name do
        throw <| IO.userError s!"no record of the environment of the compile of {m.name} (`env -0` in Lake's \
          compiles, `LAKE_COMPILE_ENV_DIR`)"
    let mut counts : Std.HashMap (String × String) Nat := {}
    for (_, vars) in baseEnvs do
      for kd in vars do counts := counts.insert kd ((counts[kd]?).getD 0 + 1)
    compileEnvJson := .arr <| (counts.toArray.qsort fun a b => a.1.1 < b.1.1 || (a.1.1 == b.1.1 && a.1.2 < b.1.2)).map
      fun ((k, d), c) => Json.mkObj [("name", .str k), ("digest", .str d), ("compiles", toJson c)]
    mon.stage "baseline snapshot 1"
    let (base, s0) ← timed (snapshotTree rootDir owners.traces)
    progress s!"baseline build 1: exit {rc0} in {b0} ms; snapshot of {base.size} files in {s0} ms; cone {cone.size} \
      modules, {editedAll.size} edited"
    checkSources base originals
    IO.FS.createDirAll (tmp / "base")
    for m in editedAll do
      unless base.contains (ownedPath m "olean") do
        throw <| IO.userError s!"the build did not build {m}, which the report edits: name targets that build it"
      for k in #["olean", "ilean", "c"] do
        let p := fileOf m k
        if ← p.pathExists then IO.FS.writeBinFile (tmp / "base" / s!"{m}.{k}") (← IO.FS.readBinFile p)
    -- The baseline built again: a file that differs is not a function of the sources, and no proposal whose cone
    -- holds it can be certified
    mon.stage "baseline build 2"
    let (rc1, b1) ← timed build
    checkEnv baseEnvs "the baseline's second build"
    mon.stage "baseline snapshot 2"
    let (base2, s1) ← timed (snapshotTree rootDir owners.traces)
    progress s!"baseline build 2: exit {rc1} in {b1} ms; snapshot of {base2.size} files in {s1} ms"
    checkSources base2 originals
    let d0 ← diffSnapshots base base2 owners root #[] {} noHeader
    baseJson := Json.mkObj [("build", toJson rc0.toNat), ("repeat", toJson rc1.toNat), ("files", toJson base.size),
      ("ms", msJson #[b0, b1] #[s0, s1]),
      ("tree", .str (treeDigest base)), ("modules", .arr <| cone.filterMap fun m =>
        let o := outputsIn base owners m.name
        if o.isEmpty then none else some (Json.mkObj [("name", nameJson m.name), ("outputs", outputsJson o)]))]
    if rc1 != 0 then
      detBuild := rc1
      let reason := s!"the build without the proposals does not repeat: its second build exits {rc1}"
      plainState := markAll plainState editedAll "invalid" reason
      replState := markAll replState editedAll "invalid" reason
    for (m, ks) in d0.modules do
      nondet := nondet.push <| Json.mkObj
        [("name", nameJson m), ("outputs", .arr (ks.map .str)), ("when", .str "baseline")]
      for k in ks do
        nondetOutputs := nondetOutputs.insert (m, k)
        if let some p := kindPath m k then
          for dg in #[base.digests[p]?, base2.digests[p]?].filterMap id do
            unless ((origDigests[p]?).getD #[]).contains dg do
              origDigests := origDigests.insert p (((origDigests[p]?).getD #[]).push dg)
      let reason := s!"the outputs of {m} differ between two builds of the same sources \
        ({", ".intercalate ks.toList})"
      plainState := markAll plainState (holding m editedAll) "invalid" reason
      replState := markAll replState (holding m editedAll) "invalid" reason
    for p in d0.files do
      nondet := nondet.push <| Json.mkObj [("path", .str p), ("when", .str "baseline")]
      nondetFiles := nondetFiles.insert p
      let reason := s!"the file {p} differs between two builds of the same sources"
      plainState := markAll plainState editedAll "invalid" reason
      replState := markAll replState editedAll "invalid" reason
    -- Rounds: the plain removals first, then the replacements on top of those that hold. Each phase keeps the
    -- candidates verified together so far (`accepted`) and a queue of groups still to try; a round tries `accepted`
    -- and the queue's first group. A pass is the rounds and then the restored build; a round's repeat or a restored
    -- build that makes a verified proposal invalid starts another pass of the others (steps 7, 10)
    let mut plainAccepted : Array Name := #[]
    let mut kind := "removals"
    let mut accepted : Array Name := #[]
    let mut queue : Array (Array Name) := #[]
    let firstPlain := (rows.filter fun r =>
      (!r.remove.isEmpty || a.plant? == some r.name) && !plainState.contains r.name).map (·.name)
    unless firstPlain.isEmpty do queue := #[firstPlain]
    let mut pass := 1
    -- At most this many passes: one that ends by making a verified proposal invalid, at the limit, leaves no proposal
    -- of it verified
    let passLimit := 3
    let mut snap3 : Snapshot := {}
    -- Whether a round built since the last restored build (at first, none was built: the restored build must run)
    let mut dirty := true
    -- The verified proposals a round's repeat made invalid, and that round: the pass ends with it
    let mut roundHit : Array Name := #[]
    let mut roundHitAt := 0
    -- The plain removals and the replacements an earlier pass verified, which this pass tries again
    let mut carried : Std.HashSet Name := {}
    let mut carriedRepl : Std.HashSet Name := {}
    repeat
      repeat
        if queue.isEmpty then
          if kind == "removals" then
            plainAccepted := accepted
            kind := "replacements"
            accepted := #[]
            let firstRepl := (rows.filter fun r =>
              r.replace.isSome && !plainState.contains r.name && !replState.contains r.name).map (·.name)
            unless firstRepl.isEmpty do queue := #[firstRepl]
            continue
          else break
        -- The round cap: every candidate no round decided is `unverified`, the replacements not tried among them
        if let some cap := a.maxRounds? then
          if rounds.size ≥ cap then
            let reason := s!"the round cap (--max-rounds {cap}) was reached before a round decided it"
            let again := s!"the round cap (--max-rounds {cap}) was reached before pass {pass} built it again"
            let left := queue.foldl (· ++ ·) #[]
            if kind == "removals" then
              plainState := markAll plainState (left.filter carried.contains) "unverified" again
              plainState := markAll plainState left "unverified" reason
              let replLeft := (rows.filter fun r => r.replace.isSome).map (·.name)
              replState := markAll replState (replLeft.filter carriedRepl.contains) "unverified" again
              replState := markAll replState replLeft "unverified" reason
            else
              replState := markAll replState (left.filter carriedRepl.contains) "unverified" again
              replState := markAll replState left "unverified" reason
            progress s!"round cap {cap} reached: {left.size} candidates unverified"
            break
        let group := queue[0]!
        let (plainNow, replNow) :=
          if kind == "removals" then (accepted ++ group, #[]) else (plainAccepted, accepted ++ group)
        let wrote ← writeSources plainNow replNow
        dirty := true
        let editedNow := plainNow ++ replNow.filter (!plainNow.contains ·)
        let coneNow := coneOf editedNow
        let n := rounds.size + 1
        mon.stage s!"round {n} build 1"
        let (rc, bt) ← timed build
        checkEnv baseEnvs s!"round {n}"
        mon.stage s!"round {n} snapshot 1"
        let (snap, st) ← timed (snapshotTree rootDir owners.traces)
        checkSources snap wrote
        mon.stage s!"round {n} build 2"
        let (rcR, btR) ← timed build
        checkEnv baseEnvs s!"round {n}'s second build"
        mon.stage s!"round {n} snapshot 2"
        let (snapR, stR) ← timed (snapshotTree rootDir owners.traces)
        checkSources snapR wrote
        let ms := (#[bt, btR], #[st, stR])
        progress s!"round {n} ({kind}): {group.size} tried, {editedNow.size} edited, cone {coneNow.size} modules: \
          builds exit {rc}/{rcR} in {bt}/{btR} ms; snapshots in {st}/{stR} ms"
        let dR ← diffSnapshots snap snapR owners root #[] {} noHeader
        if rc != rcR || !dR.isEmpty then
          -- The round's two builds differ: nothing compared of what differs means anything, in this round, an earlier
          -- one or a later one. Each proposal of the run whose cone holds a module that differs is invalid, and each
          -- one when a file no module owns differs, as the baseline's repeat does: the verified ones, the group's,
          -- and those still queued, which leave the queue. When the exits differ, or when that makes no proposal
          -- newly invalid (what differs lies outside every cone not decided yet), the group is: its replacements
          -- alone in the replacements' phase, since nothing names their plain removals. A verified proposal made
          -- invalid ends the pass: the others verified with it go back to the rounds without it (a new pass, below)
          let mut named : Std.HashMap Name String := {}
          for (m, ks) in dR.modules do
            nondet := nondet.push <| Json.mkObj
              [("name", nameJson m), ("outputs", .arr (ks.map .str)), ("when", .str s!"round {n}")]
            for k in ks do nondetOutputs := nondetOutputs.insert (m, k)
            for r in holding m editedAll do
              unless named.contains r do
                named := named.insert r s!"round {n}: the outputs of {m} differ between two builds of the same \
                  sources ({", ".intercalate ks.toList})"
          for p in dR.files do
            nondet := nondet.push <| Json.mkObj [("path", .str p), ("when", .str s!"round {n}")]
            nondetFiles := nondetFiles.insert p
            for r in editedAll do
              unless named.contains r do
                named := named.insert r s!"round {n}: the file {p} differs between two builds of the same sources"
          -- `markAll` keeps every earlier decision; a proposal is newly invalid when one of its proposals not decided
          -- before is now
          let mut inv : Array Name := #[]
          for r in editedAll do
            let some reason := named[r]? | continue
            let (p0, q0) := (plainState.contains r, replState.contains r)
            plainState := markAll plainState #[r] "invalid" reason
            replState := markAll replState #[r] "invalid" reason
            if (hasPlain r && !p0) || (hasRepl r && !q0) then inv := inv.push r
          if rc != rcR || inv.isEmpty then
            if rc != rcR && detBuild == 0 then detBuild := if rcR != 0 then rcR else rc
            let reason := if rc != rcR then s!"round {n}: its two builds exit {rc} and {rcR}"
              else s!"round {n}: its two builds differ outside its candidates' cones"
            for r in group do
              if kind == "removals" then
                unless plainState.contains r do
                  plainState := plainState.insert r ("invalid", reason)
                  replState := markAll replState #[r] "invalid" reason
                  unless inv.contains r do inv := inv.push r
              else unless replState.contains r do
                replState := replState.insert r ("invalid", reason)
                unless inv.contains r do inv := inv.push r
          -- The verified proposals among them: plain removals verified so far, and replacements in their phase
          let plainAccNow := if kind == "removals" then accepted else plainAccepted
          let replAccNow := if kind == "removals" then #[] else accepted
          let hitAcc := plainAccNow.filter plainState.contains ++
            replAccNow.filter fun r => replState.contains r && !plainAccNow.contains r
          let decided (r : Name) : Bool := if kind == "removals" then plainState.contains r else replState.contains r
          queue := (queue.map (·.filter (!decided ·))).filter (!·.isEmpty)
          progress s!"round {n}: {inv.size} invalid, as its two builds differ"
          rounds := rounds.push
            { kind := kind, pass := pass, edited := editedNow, tried := group, builds := (rc, rcR), repeatDiff := dR,
              invalid := inv, ms := ms }
          if let some r := rounds.back? then roundLine n r
          unless hitAcc.isEmpty do
            roundHit := hitAcc
            roundHitAt := n
            break
          continue
        let dAll ← diffSnapshots base snap owners root editedNow ignore sameHeader
        -- A module outside the round's cone (no edited source in its closure by imports) is not out of the edit's
        -- reach: Lake puts a precompiled library's whole shared library in the trace of each importer of any of its
        -- modules (`Module.fetchImportLibs`), so an edit relinks it, and such a module compiles again and can see the
        -- edit (the library's digest, a source it reads). So a difference of such a module is excepted only when it is
        -- not the edit's: an output seen to differ between two builds of the same sources whose value in the round is
        -- one that a build of the original sources gave it (`origDigests`); or, of a module whose differences are only
        -- its message log or such outputs, a kind that differs between the round's compile and a compile again on the
        -- round's sources, which is recorded as a difference between two builds of the same sources (`when` `round
        -- <n>`, with its module, for the guard and the later rounds) and makes each proposal whose cone holds the
        -- module invalid. Every other difference, a kind the two compiles agree on among them, is the round's
        let fromOriginal (m : Name) (k : String) : Bool := nondetOutputs.contains (m, k) &&
          match kindPath m k with
          | some p => match snap.digests[p]? with
            | some dg => ((origDigests[p]?).getD #[]).contains dg
            | none => false
          | none => false
        let outsideAgain := dAll.modules.filterMap fun (m, ks) =>
          if coneNow.contains m || !ks.all (fun k => k == "log" || nondetOutputs.contains (m, k)) then none
          else
            let rest := ks.filter (!fromOriginal m ·)
            if rest.isEmpty then none else some (m, rest)
        let mut noise : Std.HashMap Name (Array String) := {}
        if rc == 0 && !outsideAgain.isEmpty then
          let againMods := mods.filter fun m => outsideAgain.any (·.1 == m.name)
          mon.stage s!"round {n} compile again"
          let (rcA, btA) ← timed (buildOf againMods (againMods.map fun m => s!"+{m.name}"))
          checkEnv baseEnvs s!"round {n}'s compile again"
          progress s!"round {n}: {againMods.size} modules outside its cone compiled again on its sources in {btA} ms, \
            exit {rcA}"
          if rcA == 0 then
            for (m, ks) in outsideAgain do
              let files := (owners.byModule[m]?).getD #[]
              let mut ns : Array String := #[]
              for k in ks do
                if let some (_, p, _) := files.find? (·.1 == k) then
                  let f : FilePath := ⟨p⟩
                  let now : Option String ← if ← f.pathExists then
                      pure (some (← snapDigest f (owned := owners.traces.contains p)).1)
                    else pure none
                  if now != snap.digests[p]? || true then ns := ns.push k
              unless ns.isEmpty do noise := noise.insert m ns
        for (m, ks) in noise do
          let fresh := ks.filter fun k => !nondetOutputs.contains (m, k)
          unless fresh.isEmpty do
            nondet := nondet.push <| Json.mkObj
              [("name", nameJson m), ("outputs", .arr (fresh.map .str)), ("when", .str s!"round {n}")]
          for k in ks do nondetOutputs := nondetOutputs.insert (m, k)
          let reason := s!"round {n}: the outputs of {m} differ between two builds of the same sources \
            ({", ".intercalate ks.toList})"
          for r in holding m editedAll do
            plainState := markAll plainState #[r] "invalid" reason
            replState := markAll replState #[r] "invalid" reason
        unless noise.isEmpty do
          let decided (r : Name) : Bool := if kind == "removals" then plainState.contains r else replState.contains r
          queue := (queue.map (·.filter (!decided ·))).filter (!·.isEmpty)
        let (excepted, kept) := dAll.splitSeen (!coneNow.contains ·) fun m k =>
          fromOriginal m k || ((noise[m]?).getD #[]).contains k
        let d := { dAll with modules := kept }
        let built := (mods.filter (coneNow.contains ·.name)).filterMap fun m =>
          let o := outputsIn snap owners m.name
          if o.isEmpty then none else some (m.name, o)
        if let some p := a.plant? then
          if plantSeen.isNone && kind == "removals" && group.contains p then
            plantSeen := some (((d.modules.find? (·.1 == p)).map (·.2)).getD #[])
        if rc == 0 && d.isEmpty then
          lastPass := wrote
          accepted := accepted ++ group
          queue := queue.extract 1 queue.size
          progress s!"round {n}: passed"
          rounds := rounds.push
            { kind := kind, pass := pass, edited := editedNow, tried := group, builds := (rc, rcR), built := built,
              excepted := excepted, ms := ms }
          if let some r := rounds.back? then roundLine n r
          continue
        -- The modules of the build graph that differ blame the group's candidates of their closure (`blame`); what
        -- no candidate is named for (a file no module owns, a module outside the graph, a failed build with nothing
        -- that differs) splits the group in halves, each tried on its own, down to a single candidate, which it drops
        let blamed := blame d.modules group (rc == 0)
        let mut drop := blamed.foldl (init := #[]) fun acc (_, _, bs) => bs.foldl (init := acc) fun acc b =>
          if acc.contains b then acc else acc.push b
        let blamedFiles := d.files.map (·, if drop.isEmpty then group else #[])
        let mut split := false
        if drop.isEmpty then
          if group.size == 1 then drop := group
          else split := true
        for x in drop do
          let reason := match blamed.find? fun (_, _, bs) => bs.contains x with
            | some (m, ks, _) =>
              if rc == 0 && ks.contains "missing" && x != m && !(closureOf m).contains x then
                s!"round {n}: {m} is no longer built: an import {x} removes is {m} or imports it"
              else s!"round {n}: the outputs of {m} differ ({", ".intercalate ks.toList})"
            | none => match d.files[0]?, d.modules[0]? with
              | some p, _ => s!"round {n}: the file {p} differs"
              | none, some (m, ks) => s!"round {n}: the outputs of {m} differ ({", ".intercalate ks.toList})"
              | none, none => s!"round {n}: the build failed (exit {rc}) with nothing that differs"
          if kind == "removals" then
            plainState := markAll plainState #[x] "dropped" reason
            replState := markAll replState #[x] "dropped" reason
          else
            replState := markAll replState #[x] "dropped" reason
        let rest := group.filter (!drop.contains ·)
        queue := queue.extract 1 queue.size
        if split then
          let h := group.size / 2
          queue := #[group.extract 0 h, group.extract h group.size] ++ queue
        else if !rest.isEmpty then
          queue := #[rest] ++ queue
        progress s!"round {n}: {drop.size} dropped{if split then ", the group split in halves" else ""}"
        rounds := rounds.push
          { kind := kind, pass := pass, edited := editedNow, tried := group, builds := (rc, rcR), built := built,
            differ := blamed, differFiles := blamedFiles, excepted := excepted, dropped := drop, split := split,
            ms := ms }
        if let some r := rounds.back? then roundLine n r
      -- The verified proposals this pass made invalid, and where: a round's repeat (above), or the restored build
      let mut withdrawn := roundHit
      let mut withdrawnAt := s!"round {roundHitAt} of pass {pass}"
      roundHit := #[]
      -- Unless a round's repeat ended the pass so, the original sources are built again (the restored build): every
      -- file as in the baseline, but the outputs and files already seen to differ between two builds of the same
      -- sources. A pass that built nothing since the last restored build (its candidates left to the round cap) keeps
      -- that one
      if withdrawn.isEmpty && dirty then
        restore
        let tag := if pass == 1 then "restored" else s!"restored {pass}"
        mon.stage s!"{tag} build"
        let (rc3, b3) ← timed build
        progress s!"{tag} build: exit {rc3} in {b3} ms"
        checkEnv baseEnvs "the build of the restored sources"
        mon.stage s!"{tag} snapshot"
        snap3 ← snapshotTree rootDir owners.traces
        dirty := false
        checkSources snap3 originals
        let d3 ← diffSnapshots base snap3 owners root #[] {} noHeader
        if rc3 != 0 then
          if detBuild == 0 then detBuild := rc3
          errors := errors.push { module? := none, reason := s!"the build without the proposals fails after the \
            rounds (exit {rc3})" }
        -- What differs but the outputs and files already seen to differ: a log seen to differ before does not hide a
        -- `.olean` that differs now
        let (_, newMods) := d3.splitSeen (fun _ => true) fun m k => nondetOutputs.contains (m, k)
        let newFiles := d3.files.filter (!nondetFiles.contains ·)
        -- Every module output that differs here was given by two builds of the original sources
        for (m, ks) in d3.modules do
          for k in ks do
            if let some p := kindPath m k then
              for dg in #[base.digests[p]?, snap3.digests[p]?].filterMap id do
                unless ((origDigests[p]?).getD #[]).contains dg do
                  origDigests := origDigests.insert p (((origDigests[p]?).getD #[]).push dg)
        for (m, ks) in newMods do
          nondet := nondet.push <| Json.mkObj
            [("name", nameJson m), ("outputs", .arr (ks.map .str)), ("when", .str tag)]
        for p in newFiles do
          nondet := nondet.push <| Json.mkObj [("path", .str p), ("when", .str tag)]
        -- A module whose remaining differences are only its message log (`log`: a trace read as a message log in both
        -- snapshots) is not a function of the sources in its messages alone: every proposal whose cone holds it is
        -- `invalid` (a verdict that compared it means nothing), but one left `unverified` and the planted module
        -- dropped for its plant (`--plant`: the control saw it). Any other difference refuses the run: the
        -- workspace did not come back to the baseline
        let (logOnly, fatal) := newMods.partition fun (_, ks) => ks.all (· == "log")
        let accNow := if kind == "removals" then accepted else plainAccepted ++ accepted
        let mut hit : Array Name := #[]
        for (m, _) in logOnly do
          nondetOutputs := nondetOutputs.insert (m, "log")
          let reason := s!"the message log of {m} differs between two builds of the same sources \
            ({if pass == 1 then "the restored build" else s!"the restored build of pass {pass}"})"
          for r in holding m editedAll do
            if a.plant? == some r && ((plainState[r]?).map (·.1)) == some "dropped" then continue
            if accNow.contains r && !hit.contains r then hit := hit.push r
            unless ((plainState[r]?).map (·.1)) == some "unverified" do
              plainState := plainState.insert r ("invalid", reason)
            unless ((replState[r]?).map (·.1)) == some "unverified" do
              replState := replState.insert r ("invalid", reason)
        unless fatal.isEmpty && newFiles.isEmpty do
          errors := errors.push { module? := none, reason := s!"the build without the proposals does not repeat \
            after the rounds: {fatal.size} modules and {newFiles.size} other files differ from the first one" }
        if errors.isEmpty then
          withdrawn := hit
          withdrawnAt := s!"the restored build of pass {pass}, after round {rounds.size}"
      if withdrawn.isEmpty then break
      -- The one transition from a verified set that lost members: the others verified with them passed only together
      -- with them, so their patches alone were never built. The set is withdrawn (no patch comes from its builds), and
      -- its survivors go back to the rounds as a new pass, the plain removals first as one group, then the rest of
      -- this phase's queue, then the replacements; or, at the pass limit, they and every candidate not yet decided
      -- are `unverified` (no build showed them to fail, and none built them as a set: `invalid` is a shown failure)
      let plainAcc := if kind == "removals" then accepted else plainAccepted
      let replAcc := if kind == "removals" then #[] else accepted
      let others := (plainAcc ++ replAcc.filter (!plainAcc.contains ·)).filter fun r =>
        !withdrawn.contains r && (!plainState.contains r || !replState.contains r)
      let pending := if kind == "removals" then queue else #[]
      accepted := #[]
      plainAccepted := #[]
      lastPass := {}
      if pass ≥ passLimit then
        let reason := s!"not verified as a set: the pass limit ({passLimit}) was reached after {withdrawnAt}, made \
          {withdrawn[0]!} invalid"
        let undecided := s!"the pass limit ({passLimit}) was reached after {withdrawnAt}, before a round decided it"
        for r in others do
          unless plainState.contains r do plainState := plainState.insert r ("unverified", reason)
          unless replState.contains r do replState := replState.insert r ("unverified", reason)
        plainState := markAll plainState (pending.foldl (· ++ ·) #[]) "unverified" undecided
        replState := markAll replState ((rows.filter fun r => r.replace.isSome).map (·.name)) "unverified" undecided
        queue := #[]
        progress s!"{withdrawnAt}: {withdrawn.size} verified proposals invalid, at the \
          pass limit ({passLimit}): the {others.size} others verified with them are unverified"
        -- The last restored build stands, or, after a round's repeat, one more is built
        if dirty then continue else break
      let again := plainAcc.filter (!plainState.contains ·)
      progress s!"{withdrawnAt}: {withdrawn.size} verified proposals invalid; pass \
        {pass + 1} tries the {again.size} other plain removals again without them, and then the replacements"
      pass := pass + 1
      kind := "removals"
      -- Every proposal an earlier pass verified and none has decided since, accumulated over the passes
      carried := (again.foldl (·.insert ·) carried).toArray.foldl (init := {}) fun s r =>
        if plainState.contains r then s else s.insert r
      carriedRepl := (replAcc.foldl (·.insert ·) carriedRepl).toArray.foldl (init := {}) fun s r =>
        if replState.contains r then s else s.insert r
      queue := (if again.isEmpty then #[] else #[again]) ++ pending
    -- Every file read once more: one that changed since the last snapshot was changed by no build `verify` ran, and
    -- nothing read before can be trusted. The test hook runs its command just before, as such a writer could
    if let some cmd ← IO.getEnv "USAGE_IMPORTS_TEST_BEFORE_FINAL_READ" then
      discard <| IO.Process.output { cmd := "sh", args := #["-c", cmd] }
    mon.stage "final read"
    let final ← snapshotTree rootDir owners.traces
    let dF ← diffSnapshots snap3 final owners root #[] {} noHeader
    unless dF.isEmpty do
      throw <| IO.userError s!"the workspace changed outside the build after `verify` last read it: the files \
        {(dF.files ++ dF.modules.map (toString ·.1)).toList}"
  finally
    restore
    IO.FS.removeDirAll tmp
  -- Each row, its states and its patch: the edit the last round whose builds held wrote, derived again from the
  -- original source and the row, which must give the same bytes
  let stateOf (st : Std.HashMap Name (String × String)) (has : Bool) (n : Name) : String :=
    if !has then "none" else ((st[n]?).map (·.1)).getD "verified"
  let mut rowsJson : Array Json := #[]
  let mut states : Array String := #[]
  for r in rows do
    let remove := stateOf plainState (!r.remove.isEmpty) r.name
    let replace := stateOf replState r.replace.isSome r.name
    states := states.push remove |>.push replace
    let reason := ((plainState[r.name]?).map (·.2)) <|> ((replState[r.name]?).map (·.2))
    let mut patch := Json.null
    if remove == "verified" || replace == "verified" then
      let (dropped, adds) := if replace == "verified" then r.replace.getD (#[], #[]) else (#[], #[])
      let rm := (if remove == "verified" then r.remove else #[]) ++ dropped
      let orig := (originals[r.name]?).getD .empty
      match lastPass[r.name]? with
      | none => errors := errors.push (.of r.name "no round whose builds held edited it, yet its row is verified")
      | some built =>
        if (← editSource (srcOf r.name) orig rm adds false) != built then
          errors := errors.push (.of r.name "its verified edit is not the source the round whose builds held built")
        else patch := patchJson (relTo root (canonSrc r.name)) orig built rm adds
    -- A row with a patch carries its cone: the modules whose outputs its verdict compared, its own and every module
    -- of the build graph that imports it, directly or not (`coneOf`); `apply` reads it, and computes none
    let cone := if patch.isNull then [] else
      [("cone", .arr (((coneOf #[r.name]).toArray.qsort nameLt).map nameJson))]
    rowsJson := rowsJson.push <| Json.mkObj <| [("name", nameJson r.name), ("remove", .str remove),
      ("replace", .str replace), ("reason", reason.elim .null .str), ("patch", patch)] ++ cone
  -- Each difference between two builds of the same sources, with the modules of the build graph it stands for: a
  -- module's, that module, when the graph holds it; a file's, the modules linked into the library it belongs to
  -- (`Owners.libOf?`); else none, which `apply` refuses
  let differJson := nondet.map fun e =>
    let ms : Array Name := match (e.getObjValD "name"), (e.getObjValD "path").getStr? with
      | .arr _, _ => match nameOfJson (e.getObjValD "name") with
        | .ok m => if graph.contains m then #[m] else #[]
        | .error _ => #[]
      | _, .ok p => (owners.libOf? (if p.startsWith "/" then p else root ++ "/" ++ p)).getD #[]
      | _, _ => #[]
    e.setObjVal! "modules" (.arr ((ms.qsort nameLt).map nameJson))
  let mut plantJson := Json.null
  if let some p := a.plant? then
    let ks := plantSeen.getD #[]
    let detected := !ks.isEmpty && (plainState[p]?).any (·.1 == "dropped")
    plantJson := Json.mkObj [("module", nameJson p), ("detected", toJson detected), ("outputs", .arr (ks.map .str))]
    unless detected do
      errors := errors.push (.of p "the comparison did not see the declaration planted in it")
  let status :=
    if !errors.isEmpty || states.contains "invalid" then "invalid"
    else if states.contains "dropped" then "dropped"
    else if states.contains "unverified" then "unverified" else "verified"
  let fields : Array (String × Json) := #[
    ("version", toJson 1), ("status", .str status), ("githash", .str Lean.githash),
    ("source", sourceJson), ("toolchain", toolchainJson), ("environment", envJson), ("inputs", inputsJson),
    ("targets", .arr (a.targets.map .str)), ("specs", .arr (specs.map .str)),
    ("scope", match plan with
      | .scope specs sc => Json.mkObj [("specs", .arr (specs.map .str)),
          ("modules", toJson sc.modules.size),
          ("targets", .arr ((sc.targets.toArray.qsort fun (p, t) (q, u) => nameLt p q || (p == q && nameLt t u)).map
            fun (p, t) => Json.mkObj [("package", nameJson p), ("target", nameJson t)])),
          ("packages", .arr ((sc.packages.toArray.qsort nameLt).map nameJson)),
          ("outside", .arr scopeOutJson), ("traces", scopeTraceJson)]
      | _ => .null),
    ("roots", match plan with
      | .roots rr sc => Json.mkObj [("file", .str rr.path.toString), ("digest", .str rr.digest),
          ("specs", toJson rr.specs.size), ("closure", toJson sc.modules.size),
          ("targets", toJson sc.targets.size),
          ("graphs", .arr <| rr.graphs.map fun g => Json.mkObj [("file", .str g.path.toString),
            ("digest", .str g.digest), ("modules", toJson g.modules)]),
          ("outside", .arr rootsOutJson),
          ("opaqueOutside", Json.mkObj ((rootsOpaque.toArray.qsort (·.1 < ·.1)).toList.map fun (k, c) =>
            (k, toJson c)))]
      | _ => .null),
    ("baseline", baseJson),
    ("rounds", .arr (rounds.map (·.json))),
    ("rows", .arr rowsJson),
    ("determinism", Json.mkObj [("build", toJson detBuild.toNat), ("differ", .arr differJson)]),
    ("compileEnvironment", compileEnvJson),
    ("plant", plantJson),
    ("errors", .arr (errors.map (·.toJson)))]
  for e in errors do mon.emit s!"{e.module?.getD .anonymous}: {e.reason}"
  for r in rows do
    if let some (s, reason) := (plainState[r.name]?) <|> (replState[r.name]?) then
      mon.emit s!"{r.name}: {s}: {reason}"
  mon.state.modify ({ · with stage := "done" })
  mon.finish status none fields
  return if status == "invalid" then 2 else if status == "verified" then 0 else 1

/-- Runs `lake usage-imports verify <args>` in the workspace `ws` and returns its exit code. Any error of the command
itself (an argument, an unreadable or malformed file, a failed build without the proposals, SIGTERM) is exit 2, with
a record marked `incomplete` that names the stage it stopped in, sealed with the log. -/
public def verify (ws : Workspace) (args : List String) : IO UInt32 := do
  let a? ← match parseVerifyArgs args {} with
    | .ok a => pure (some a)
    | .error e => do
      IO.eprintln s!"error: lake usage-imports verify: {e}"
      pure none
  let some a := a? | return 2
  let mon? ← match ← (Monitor.start (if a.coverage?.isSome then none else a.out?) a.log? a.progressSeconds).toBaseIO with
    | .ok m => pure (some m)
    | .error e => do
      IO.eprintln s!"error: lake usage-imports verify: cannot start the run's log or record: {e}"
      pure none
  let some mon := mon? | return 2
  try runVerify ws a mon
  catch e =>
    IO.eprintln s!"error: lake usage-imports verify: {e}"
    try mon.finish "incomplete" (some (toString e)) (Monitor.incomplete (toString e))
    catch e' => IO.eprintln s!"error: lake usage-imports verify: cannot seal the run's record: {e'}"
    return 2
  finally
    mon.close

/-- The writer of `apply` (`python3 -c applyScript apply PLAN JOURNAL` and `rollback JOURNAL`). `apply` reads PLAN, a
JSON array of `{"target", "staged"}`: each target, a regular file, gets the bytes of its staged file. For each target
it creates a temporary file in the target's directory under a name no file has (`O_CREAT|O_EXCL|O_NOFOLLOW`, so it
neither replaces a file nor follows a link), writes the new bytes, gives it the target's mode and, where permitted,
its owner, and syncs it. Only then does it write JOURNAL (exclusive create, synced): each target's original bytes,
mode, owner and temporary file, and the digest of its new bytes. Then it renames each temporary file over its target,
syncs the directories and removes JOURNAL. A failed rename rolls the tree back at once. `rollback` puts each target
of JOURNAL back to its original bytes, mode and owner, removes each temporary file of JOURNAL that still holds the new
bytes, removes JOURNAL, and prints how many targets it put back. -/
def applyScript : String := "import base64, hashlib, json, os, stat, sys
def fsync_dir(d):
    fd = os.open(d, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)
def write_new(target, data, mode, uid, gid):
    d, b = os.path.split(target)
    n = 0
    while True:
        tmp = os.path.join(d, '.%s.usage-imports-apply.%d.%d' % (b, os.getpid(), n))
        try:
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            break
        except FileExistsError:
            n += 1
    try:
        view = memoryview(data)
        while view:
            view = view[os.write(fd, view):]
        os.fchmod(fd, mode)
        try:
            os.fchown(fd, uid, gid)
        except PermissionError:
            pass
        os.fsync(fd)
    except BaseException:
        os.close(fd)
        os.unlink(tmp)
        raise
    os.close(fd)
    return tmp
def read_regular(p):
    st = os.lstat(p)
    if not stat.S_ISREG(st.st_mode):
        raise SystemExit('%s is not a regular file' % p)
    with open(p, 'rb') as f:
        return st, f.read()
def rollback(journal):
    with open(journal) as f:
        entries = json.load(f)
    put_back = 0
    for e in entries:
        orig = base64.b64decode(e['original'])
        try:
            _, cur = read_regular(e['target'])
        except (OSError, SystemExit):
            cur = None
        if cur != orig:
            tmp = write_new(e['target'], orig, e['mode'], e['uid'], e['gid'])
            os.replace(tmp, e['target'])
            put_back += 1
        try:
            _, left = read_regular(e['temp'])
            if hashlib.sha256(left).hexdigest() == e['new']:
                os.unlink(e['temp'])
        except (OSError, SystemExit):
            pass
    for d in sorted({os.path.dirname(e['target']) for e in entries}):
        fsync_dir(d)
    os.unlink(journal)
    fsync_dir(os.path.dirname(os.path.abspath(journal)))
    return put_back
if sys.argv[1] == 'rollback':
    print(rollback(sys.argv[2]))
    sys.exit(0)
with open(sys.argv[2]) as f:
    plan = json.load(f)
journal = sys.argv[3]
entries = []
try:
    for p in plan:
        st, orig = read_regular(p['target'])
        with open(p['staged'], 'rb') as f:
            new = f.read()
        mode = stat.S_IMODE(st.st_mode)
        tmp = write_new(p['target'], new, mode, st.st_uid, st.st_gid)
        entries.append({'target': p['target'], 'temp': tmp, 'mode': mode, 'uid': st.st_uid, 'gid': st.st_gid,
                        'original': base64.b64encode(orig).decode(), 'new': hashlib.sha256(new).hexdigest()})
    fd = os.open(journal, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        os.write(fd, json.dumps(entries).encode())
        os.fsync(fd)
    finally:
        os.close(fd)
    fsync_dir(os.path.dirname(os.path.abspath(journal)))
except BaseException:
    for e in entries:
        os.unlink(e['temp'])
    raise
try:
    for e in entries:
        os.replace(e['temp'], e['target'])
    for d in sorted({os.path.dirname(e['target']) for e in entries}):
        fsync_dir(d)
except BaseException as err:
    rollback(journal)
    raise SystemExit('a rename failed, so every target was put back: %s' % err)
os.unlink(journal)
fsync_dir(os.path.dirname(os.path.abspath(journal)))
"

/-- `lake usage-imports apply --verification <verify.json>` (`INTERFACE.md`, section `apply`): writes the patch of every
verified row of the output of `verify`, and nothing else, all or none. First every file the verification records as
an input must have its recorded digest; each patch must apply to the source `verify` edited (its `before` digest) and
give the source it built (its `after` digest); and each target must be writable. Then `applyScript` writes them, with
a journal (`<verify.json>.journal`) of the originals, which a run that finds it rolls the tree back from. Each target
is read back after: what was certified is what the file must hold. A verification with errors certifies no edit. -/
def runApply (path : FilePath) : IO UInt32 := do
  let journal : FilePath := ⟨path.toString ++ ".journal"⟩
  let helper (args : Array String) : IO IO.Process.Output := do
    match ← (IO.Process.output { cmd := "python3", args := #["-c", applyScript] ++ args }).toBaseIO with
    | .ok o => pure o
    | .error e => throw <| IO.userError s!"cannot run python3, which writes the patches: {e}"
  -- An earlier apply of this verification stopped between its renames: the tree goes back to the originals first
  if ← journal.pathExists then
    let o ← helper #["rollback", journal.toString]
    unless o.exitCode == 0 do
      throw <| IO.userError s!"an earlier apply of {path} stopped part way (its journal {journal} is there), and \
        putting the originals back failed: {o.stderr}"
    throw <| IO.userError s!"an earlier apply of {path} stopped part way: its journal {journal} put \
      {o.stdout.trimAscii.copy} files back to their originals, so the tree is as `verify` read it; run apply again"
  let v ← readJsonFile "verification" path
  let ex {α : Type} (e : Except String α) : IO α := IO.ofExcept e
  unless (← ex ((field v "version").bind (·.getNat?))) == 1 do
    throw <| IO.userError s!"{path} is not a version 1 verification"
  if (v.getObjValD "status").getStr?.toOption == some "incomplete" then
    throw <| IO.userError s!"the verification {path} is incomplete (its run did not end), so it certifies no edit"
  unless (← ex ((field v "errors").bind (·.getArr?))).isEmpty do
    throw <| IO.userError s!"the verification {path} has errors, so it certifies no edit"
  -- The cone guard. A difference between two builds of the same sources (any `when`: `baseline`, `round <n>`,
  -- `restored`, `restored <pass>`) of a module in the cone of a row this would write means that row's verdict
  -- compared bytes that are not a function of the sources. `verify` writes each such row's cone and the modules of
  -- the build graph each difference stands for; this reads them and computes neither, so a row without its cone or
  -- with a cone that does not hold its own module, a difference that stands for no module of the graph (a module the
  -- graph lacks, a file of no library), and a name that is not a name are refused
  let mut inCone : Std.HashMap Name Name := {}
  for r in ← ex ((field v "rows").bind (·.getArr?)) do
    if (r.getObjValD "patch").isNull then continue
    let rn ← ex ((field r "name").bind (nameOfJson ·))
    let some cone := (r.getObjValD "cone").getArr?.toOption
      | throw <| IO.userError s!"the verification {path} gives no cone for the row {rn}, so it certifies no edit"
    let names ← cone.mapM fun c => ex (nameOfJson c)
    unless names.contains rn do
      throw <| IO.userError s!"the verification {path} gives the row {rn} a cone that does not hold {rn}, so it \
        certifies no edit"
    for c in names do inCone := inCone.insert c rn
  unless inCone.isEmpty do
    for d in ← ex ((field v "determinism").bind (field · "differ") |>.bind (·.getArr?)) do
      let w := (d.getObjValD "when").getStr?.toOption.getD ""
      let what := match (d.getObjValD "name").getArr?, (d.getObjValD "path").getStr? with
        | .ok n, _ => ".".intercalate (n.toList.map fun (c : Json) => (c.getStr?.toOption.getD c.compress))
        | _, .ok p => p
        | _, _ => d.compress
      let raw := (d.getObjValD "modules").getArr?.toOption.getD #[]
      let ms := raw.filterMap fun j => (nameOfJson j).toOption
      if ms.size != raw.size then
        throw <| IO.userError s!"the verification {path} records a difference between two builds of the same \
          sources that names a module that is not a name ({what}, {w}), so it certifies no edit"
      if ms.isEmpty then
        throw <| IO.userError s!"the verification {path} records a difference between two builds of the same \
          sources that stands for no module of the build graph ({what}, {w}), so it certifies no edit"
      for m in ms do
        if let some rn := inCone[m]? then
          throw <| IO.userError s!"the verification {path} records that {m} differs between two builds of the same \
            sources ({what}, {w}), and the row {rn}'s cone holds it, so it certifies no edit"
  let dir : FilePath := ⟨← ex ((field v "source").bind (field · "dir") |>.bind (·.getStr?))⟩
  let pathOf (file : String) : FilePath := if FilePath.isAbsolute ⟨file⟩ then ⟨file⟩ else dir / file
  -- Every input `verify` read: a file that changed since is a tree no build of `verify` compared
  for f in ← ex ((field v "inputs").bind (field · "files") |>.bind (·.getArr?)) do
    let file ← ex <| (field f "path").bind (·.getStr?)
    let digest ← ex <| (field f "digest").bind (·.getStr?)
    let now ← match ← (IO.FS.readBinFile (pathOf file)).toBaseIO with
      | .ok b => pure (fileDigestOf b)
      | .error _ => pure "absent"
    unless now == digest do
      throw <| IO.userError s!"{pathOf file} is not the input `verify` read: its digest is {now}, the \
        verification's is {digest}"
  let mut edits : Array (FilePath × ByteArray × ByteArray) := #[]
  for r in ← ex <| (field v "rows").bind (·.getArr?) do
    let p := r.getObjValD "patch"
    if p.isNull then continue
    let file ← ex <| (field p "file").bind (·.getStr?)
    let before ← ex <| (field p "before").bind (·.getStr?)
    let after ← ex <| (field p "after").bind (·.getStr?)
    let remove ← ex <| (field p "remove").bind namesOfJson
    let add ← ex <| (field p "add").bind namesOfJson
    -- Each target by its canonical path (`canonPath`), so that two names of one file are one target
    let fp : FilePath ← match ← (IO.FS.realPath (pathOf file)).toBaseIO with
      | .ok r => pure r
      | .error e => throw <| IO.userError s!"{pathOf file}, which a patch edits, cannot be resolved: {e}"
    if edits.any (·.1 == fp) then throw <| IO.userError s!"the verification has two patches of {fp}"
    let src ← IO.FS.readBinFile fp
    unless fileDigestOf src == before do
      throw <| IO.userError s!"{fp} is not the source `verify` edited: its digest is {fileDigestOf src}, the \
        patch's `before` is {before}"
    let out ← editSource fp src remove add false
    unless fileDigestOf out == after do
      throw <| IO.userError s!"the patch of {fp} does not give the source `verify` built: {fileDigestOf out}, \
        not {after}"
    match ← (IO.FS.Handle.mk fp .append).toBaseIO with
    | .ok _ => pure ()
    | .error e => throw <| IO.userError s!"{fp} cannot be written: {e}"
    edits := edits.push (fp, src, out)
  -- The new sources, staged outside the tree, and written by `applyScript`
  let stage ← IO.FS.createTempDir
  try
    let mut plan : Array Json := #[]
    for h : i in [0:edits.size] do
      let (fp, _, out) := edits[i]
      let staged := stage / s!"{i}"
      IO.FS.writeBinFile staged out
      plan := plan.push <| Json.mkObj [("target", .str fp.toString), ("staged", .str staged.toString)]
    IO.FS.writeFile (stage / "plan.json") (Json.arr plan).compress
    let o ← helper #["apply", (stage / "plan.json").toString, journal.toString]
    unless o.exitCode == 0 do
      let journalLeft ← journal.pathExists
      let left := if journalLeft then
        s!"; its journal {journal} is there, so apply again puts the originals back" else ""
      throw <| IO.userError s!"writing the patches failed (exit {o.exitCode}){left}: {o.stderr.trimAscii.copy}"
  finally
    IO.FS.removeDirAll stage
  for (fp, _, out) in edits do
    let back ← IO.FS.readBinFile fp
    unless back == out do
      for (fp', src', _) in edits do IO.FS.writeBinFile fp' src'
      throw <| IO.userError s!"{fp} reads back as {fileDigestOf back}, not the source `verify` certified \
        {fileDigestOf out}, so every original was put back"
  for (fp, _, _) in edits do
    IO.println s!"usage-imports apply: {fp}: applied"
  IO.println s!"usage-imports apply: the environment `verify` recorded: \
    {fileDigestOf ((v.getObjValD "environment").compress ++ (v.getObjValD "compileEnvironment").compress).toUTF8}"
  return 0

/-- The options of a subcommand. -/
structure Args where
  manifest? : Option FilePath := none
  out? : Option FilePath := none
  readsets : Array FilePath := #[]
  reportOnly : Bool := false

def parseArgs (analyzing : Bool) : List String → Args → Except String Args
  | [], a => .ok a
  | "--manifest" :: p :: rest, a => parseArgs analyzing rest { a with manifest? := some ⟨p⟩ }
  | "--out" :: p :: rest, a => parseArgs analyzing rest { a with out? := some ⟨p⟩ }
  | "--readsets" :: p :: rest, a =>
    if analyzing then parseArgs analyzing rest { a with readsets := a.readsets.push ⟨p⟩ }
    else .error "`--readsets` is an option of `analyze`"
  | "--report-only" :: rest, a =>
    if analyzing then parseArgs analyzing rest { a with reportOnly := true }
    else .error "`--report-only` is an option of `analyze`"
  | arg :: _, _ => .error s!"unexpected argument `{arg}`"

/-- Runs `lake usage-imports <args>` and returns its exit code. Any error of the command itself (an argument, an
unreadable or malformed file) is exit 2, never 1, which means findings. -/
public def run (args : List String) : IO UInt32 := do
  try
    match args with
    | "project" :: rest =>
      let a ← IO.ofExcept <| parseArgs false rest {}
      let some manifest := a.manifest? | throw <| IO.userError "`project` needs `--manifest <chunk.json>`"
      runProject manifest a.out?
    | "analyze" :: rest =>
      let a ← IO.ofExcept <| parseArgs true rest {}
      let some manifest := a.manifest? | throw <| IO.userError "`analyze` needs `--manifest <manifest.json>`"
      runAnalyze manifest a.readsets a.out? a.reportOnly
    | ["apply", "--verification", p] => runApply ⟨p⟩
    | "apply" :: _ => throw <| IO.userError "`apply` takes `--verification <verify.json>` and nothing else"
    | cmd :: _ =>
      throw <| IO.userError s!"unknown subcommand `{cmd}`; expected `project`, `analyze`, `verify` or `apply`"
    | [] => throw <| IO.userError "expected `project`, `analyze`, `verify` or `apply`"
  catch e =>
    IO.eprintln s!"error: lake usage-imports: {e}"
    return 2

end Lake.UsageImports
