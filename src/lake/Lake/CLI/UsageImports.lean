/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Init.System.IO
public import Lake.Config.Workspace
import Init.Data.String.Legacy
import Lake.Build.Module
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
`importsOf`, as module indices: the order of the environment's modules after a legacy file's imports. A legacy file
imports at the private level, which visits every import of every module whatever its flags, each module after its own
imports, which it visits in header order, and each module once, the first time it is reached (`importModulesCore`'s
`go`, src/Lean/Environment.lean:3202-3254). The Lake test `usageImports` checks it against `Lean.importModules`
(`discovery.lean`). -/
public def discoveryOrder (importsOf : Nat → Array Nat) (roots : Array Nat) : Array Nat := Id.run do
  let mut seen : Std.HashSet Nat := {}
  let mut out : Array Nat := #[]
  -- Each frame is a module being visited and the position of its next import
  let mut stack : Array (Nat × Nat) := #[]
  for r in roots do
    if seen.contains r then continue
    seen := seen.insert r
    stack := stack.push (r, 0)
    while !stack.isEmpty do
      let (m, k) := stack.back!
      let imps := importsOf m
      if k < imps.size then
        stack := stack.set! (stack.size - 1) (m, k + 1)
        let d := imps[k]!
        unless seen.contains d do
          seen := seen.insert d
          stack := stack.push (d, 0)
      else
        stack := stack.pop
        out := out.push m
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
  let mut lost : Array Nat := #[]
  let carriers := final.filter (!mutable[·]!) ++ final.filter (mutable[·]!)
  for m in req.toArrayDesc do
    if final.contains m then continue
    match carriers.find? (cl[·]!.get m) with
    | none => lost := lost.push m
    | some a =>
      if mutable[a]! then
        props := props.modify a fun p? => some ((p?.getD (Bits.zeros n)).set m)
        unless toolchain[m]! || origins[a]!.contains m do
          let o := if recI.get m then i else (origins[i]![m]?).getD i
          origins := origins.modify a (·.insert m o)
  return (props, origins, lost)

/-- How the removals of a module are judged against what its imports still reach. `joint` judges the set of all its
removals together, the rule; `alone` judges each removal against the module's other original imports (only the
removal control of the usageImports test uses it, to show that the test sees the difference). -/
inductive Judge | joint | alone

/-- The result of an analysis: the rows of the analyzed modules, and the problems that make it invalid. -/
structure Analysis where
  rows : Array ReportRow := #[]
  problems : Array Problem := #[]

/-- The analysis of the manifest `mj` against the read sets `sets` (`INTERFACE.md`, section The rule). -/
def analyze (mj : Json) (manifest : FilePath) (sets : Array (FilePath × Json)) (judge := Judge.joint) :
    IO Analysis := do
  let entries ← IO.ofExcept <| modulesOf "manifest" manifest mj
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
  for i in [0:n] do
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
  let mut provStates : Std.HashMap Name Bits := {}
  let mut provScopes : Std.HashMap (Name × Name) Bits := {}
  let mut provClasses : Std.HashMap Name Bits := {}
  for i in [0:n] do
    let some rs := readSets[i]! | continue
    for k in rs.provStates do provStates := provStates.insert k (((provStates[k]?).getD (Bits.zeros n)).set i)
    for k in rs.provScopes do provScopes := provScopes.insert k (((provScopes[k]?).getD (Bits.zeros n)).set i)
    for k in rs.provClasses do provClasses := provClasses.insert k (((provClasses[k]?).getD (Bits.zeros n)).set i)
  -- The modules that give non-local attributes to imported declarations, with the modules that declare them; a
  -- declaring module outside the graph counts as a toolchain module's declaration does: every reader may read it
  let mut attributeGivers : Array Nat := #[]
  let mut attributeTargets : Array Bits := Array.replicate n (Bits.zeros n)
  let mut attributesToolchain : Array Bool := Array.replicate n false
  for i in [0:n] do
    let some rs := readSets[i]! | continue
    let targets := rs.provAttributes.filterMap (index[·]?)
    let outside := rs.provAttributes.any fun m => (index[m]?).isNone
    unless targets.isEmpty && !outside && !rs.provAttributesToolchain do
      attributeGivers := attributeGivers.push i
      attributeTargets := attributeTargets.set! i (targets.foldl (·.set ·) (Bits.zeros n))
      attributesToolchain := attributesToolchain.set! i (rs.provAttributesToolchain || outside)
  -- What each mutable legacy module read (`rec`), and what must stay in its reach (`need`)
  let mut recs : Array (Option Bits) := Array.replicate n none
  let mut needs : Array (Option Bits) := Array.replicate n none
  for i in [0:n] do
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
      if c.get g && (attributesToolchain[g]! || attributeTargets[g]!.meets r) then r := r.set g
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
  let reachOf := reachIn clo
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
  let discovery (importsOf : Nat → Array Nat) (roots : Array Nat) : Array Name :=
    (discoveryOrder importsOf roots).map (nodes[·]!.name)
  let toolchainOf : Array Bool := nodes.map (·.toolchain)
  -- Whether `after` is `before` with the modules that left deleted: every module that stays keeps its place
  let keepsOrder (before after : Array Name) : Bool :=
    let staying : Std.HashSet Name := after.foldl (·.insert ·) {}
    before.filter staying.contains == after
  -- The plain removals (`INTERFACE.md`, the rule, steps 1 to 5): one pass, importers first, made again after each round
  -- of the order check pins more imports. `edgePins` holds, per module, each import the order check pinned and the
  -- module whose order dropping it changed; `beforeOrders` each module's discovery order in the original graph.
  let mut edgePins : Std.HashMap Nat (Array (Nat × Nat)) := {}
  let mut beforeOrders : Std.HashMap Nat (Array Name) := {}
  let mut props : Array (Option Bits) := Array.replicate n none
  let mut origins : Array (Std.HashMap Nat Nat) := Array.replicate n {}
  let mut finals : Array (Array Nat) := deps
  let mut rows : Std.HashMap Nat ReportRow := {}
  let mut internal : Array Problem := #[]
  repeat
    props := Array.replicate n none
    origins := Array.replicate n {}
    finals := deps
    rows := {}
    internal := #[]
    let mut i := n
    while i > 0 do
      i := i - 1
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
        let fixed := imps.filter fun x => some x == initIdx? || pinnedIdx.contains x || orderPins.any (·.1 == x)
        if frozenWhy?.isNone then
          -- Each other import, from the last to the first, against the imports still kept (against all the original
          -- ones for the removal control): dropped when the rest still reaches `req` and keeps `i`'s discovery order
          let mut current? : Option (Array Name) := none
          for x in imps.reverse do
            if fixed.contains x then continue
            let base := match judge with
              | .joint => final
              | .alone => imps
            let cand := base.filter (· != x)
            unless (req.diff (reachOf cand)).isEmpty do continue
            if !beforeOrders.contains i then
              beforeOrders := beforeOrders.insert i (discovery (deps[·]!) deps[i]!)
            let original := beforeOrders[i]!
            let before := match judge with
              | .joint => current?.getD original
              | .alone => original
            let after := discovery (deps[·]!) cand
            unless keepsOrder before after do continue
            final := final.filter (· != x)
            current? := some after
        let remove := imps.filter (!final.contains ·)
        let recI := recs[i]!.getD (Bits.zeros n)
        let incomplete? := readSets[i]!.bind fun rs => if rs.complete then none else some rs.incomplete
        let whyOf (r : Nat) : String × Option Name :=
          if recI.get r then ("read", none)
          else if nodes[i]!.exports.contains nodes[r]!.name then ("exported", none)
          else if (props[i]!.map (·.get r)).getD false then
            ("consumer", some nodes[(origins[i]![r]?).getD i]!.name)
          else ("unrecorded", none)
        let keep : Array (Name × Name × String × Option Name) :=
          (final.filter fun a => some a != initIdx? && !pinnedIdx.contains a).map fun a =>
            let nm := nodes[a]!.name
            if frozenWhy?.isSome then (nm, nm, "unchanged", none)
            else if let some (_, c) := orderPins.find? (·.1 == a) then (nm, nm, "order", some nodes[c]!.name)
            else
              -- The member of `req` that only `a` reaches among the final imports, `a` itself first; none when `a`
              -- stays for `i`'s own discovery order
              let lost := req.diff (reachOf (final.filter (· != a)))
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
    -- is pinned, and the plan made again; each round pins at least one more import, so the rounds end.
    let changed : Array Bool := (Array.range n).map fun j => finals[j]!.size != deps[j]!.size
    unless changed.any id do break
    let changedBits := (Array.range n).foldl (init := Bits.zeros n) fun b j => if changed[j]! then b.set j else b
    let mut pinned := false
    for j in [0:n] do
      unless isLegacy j && (changed[j]! || clo[j]!.meets changedBits) do continue
      if !beforeOrders.contains j then
        beforeOrders := beforeOrders.insert j (discovery (deps[·]!) deps[j]!)
      let before := beforeOrders[j]!
      let after := discovery (finals[·]!) finals[j]!
      if keepsOrder before after then continue
      let staying : Std.HashSet Name := after.foldl (·.insert ·) {}
      let bf := before.filter staying.contains
      let first := ((List.range (max bf.size after.size)).find? fun k => bf[k]? != after[k]?).getD 0
      let moved := (#[bf[first]?, after[first]?].filterMap id).filterMap (index[·]?)
      let inClosure := (clo[j]!.set j).toArrayDesc.filter (changed[·]!)
      let dropped (k : Nat) : Array Nat := deps[k]!.filter (!finals[k]!.contains ·)
      let mut culprits : Array (Nat × Nat) := #[]
      for k in inClosure do
        for x in dropped k do
          if moved.any fun p => x == p || clo[x]!.get p then culprits := culprits.push (k, x)
      if culprits.isEmpty then
        for k in inClosure do
          for x in dropped k do culprits := culprits.push (k, x)
      for (k, x) in culprits do
        let ps := (edgePins[k]?).getD #[]
        unless ps.any (·.1 == x) do
          edgePins := edgePins.insert k (ps.push (x, j))
          pinned := true
    unless pinned do break
  -- Every need again, in the graph of the plain removals, whose strict closures are `clo1`
  let mut clo1 : Array Bits := #[]
  for j in [0:n] do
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
  let mut i := n
  while i > 0 do
    i := i - 1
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
  let mut clo2 : Array Bits := #[]
  for j in [0:n] do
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
  let analyzedEntries := (Array.range n).filter (fun j => nodes[j]!.analyze && !nodes[j]!.toolchain)
    |>.qsort fun a b => nodes[a]!.entry?.getD 0 < nodes[b]!.entry?.getD 0
  let out : Array ReportRow := analyzedEntries.map fun j =>
    if nodes[j]!.isModule then { name := nodes[j]!.name, status := "unsupported" }
    else rows[j]?.getD { name := nodes[j]!.name, status := "clean" }
  return { rows := out, problems := unsupported }

/-- `lake usage-imports analyze`: exit 0 clean, 1 findings (0 with `reportOnly`), 2 invalid. -/
def runAnalyze (manifest : FilePath) (readsets : Array FilePath) (out? : Option FilePath) (reportOnly : Bool)
    (judge := Judge.joint) : IO UInt32 := do
  let mj ← readJsonFile "manifest" manifest
  let sets ← readsets.mapM fun p => do return (p, ← readJsonFile "read-sets file" p)
  let a ← analyze mj manifest sets judge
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

/-- The outputs `verify` compares, by kind, at the paths Lake builds them. -/
def outputsOf (m : Module) : Array (String × FilePath) := #[
  ("olean", m.oleanFile), ("olean.private", m.oleanPrivateFile), ("olean.server", m.oleanServerFile),
  ("ilean", m.ileanFile), ("c", m.cFile), ("ir", m.irFile), ("ir.sig", m.irSigFile)]

/-- Each module's outputs present, by kind, with their digests (`fileDigestOf`). -/
abbrev Snapshot := Std.HashMap Name (Array (String × String))

/-- The digests of a file's bytes, by path, with the size and modification time the file had when it was read. -/
abbrev DigestCache := Std.HashMap String (UInt64 × IO.FS.SystemTime × String)

/-- The outputs of `mods`, digested; a file whose size and modification time are those of `cache` keeps its digest. -/
def snapshot (mods : Array Module) (cache : DigestCache) : IO (Snapshot × DigestCache) := do
  let mut snap : Snapshot := {}
  let mut cache := cache
  for m in mods do
    let mut outs := #[]
    for (k, p) in outputsOf m do
      let .ok md ← p.metadata.toBaseIO | continue
      let cached? := match cache[p.toString]? with
        | some (size, time, d) => if size == md.byteSize && time == md.modified then some d else none
        | none => none
      let d ← match cached? with
        | some d => pure d
        | none => do pure (fileDigestOf (← IO.FS.readBinFile p))
      cache := cache.insert p.toString (md.byteSize, md.modified, d)
      outs := outs.push (k, d)
    unless outs.isEmpty do snap := snap.insert m.name outs
  return (snap, cache)

/-- The import commands of a header, each with the module it names and its byte range in the source. -/
partial def importCommands (stx : Syntax) : Array (Name × Nat × Nat) :=
  if stx.getKind == ``Lean.Parser.Module.import then
    match stx.find? (·.isIdent), stx.getPos?, stx.getTailPos? with
    | some id, some p, some t => #[(id.getId, p.byteIdx, t.byteIdx)]
    | _, _, _ => #[]
  else
    stx.getArgs.foldl (fun acc a => acc ++ importCommands a) #[]

/-- The local build graph of the workspace: every module its libraries list, every module of `names` it builds, and
every local module those import, transitively, as Lake finds them (`Workspace.findModule?`); with each module's imports
as its source's header gives them. A library builds its roots' local imports though it does not list them, so the
graph holds every importer that a build of the workspace's modules reaches, from any library's root. -/
def buildGraph (ws : Workspace) (names : Array Name) :
    IO (Array Module × Std.HashMap Name (Array Name)) := do
  let mut seen : Std.HashSet Name := {}
  let mut todo : Array Module := #[]
  for pkg in ws.packages do
    for lib in pkg.leanLibs do
      for m in ← lib.getModuleArray do
        unless seen.contains m.name do
          seen := seen.insert m.name
          todo := todo.push m
  for n in names do
    unless seen.contains n do
      if let some m := ws.findModule? n then
        seen := seen.insert n
        todo := todo.push m
  let mut graph : Std.HashMap Name (Array Name) := {}
  let mut k := 0
  while h : k < todo.size do
    let m := todo[k]
    k := k + 1
    let text ← IO.FS.readFile m.leanFile
    let (header, _, _) ← Parser.parseHeader (Parser.mkInputContext text m.leanFile.toString)
    let imps := (importCommands header.raw).map (·.1)
    graph := graph.insert m.name imps
    for i in imps do
      unless seen.contains i do
        if let some d := ws.findModule? i then
          seen := seen.insert i
          todo := todo.push d
  return (todo, graph)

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

/-- A round of `verify` (`INTERFACE.md`, section `verify`). -/
structure Round where
  kind : String
  edited : Array Name
  build : UInt32
  built : Array (Name × Array (String × String)) := #[]
  /-- Each module that differs, the output kinds that differ (`missing` for an `.olean` the build did not write), and
  the modules whose proposals it blamed. -/
  differ : Array (Name × Array String × Array Name) := #[]
  dropped : Array Name := #[]

def outputsJson (ds : Array (String × String)) : Json := Json.mkObj (ds.toList.map fun (k, d) => (k, .str d))

def Round.json (r : Round) : Json := Json.mkObj [
  ("kind", .str r.kind), ("edited", namesJson r.edited), ("build", toJson r.build.toNat),
  ("built", .arr <| r.built.map fun (m, ds) => Json.mkObj [("name", nameJson m), ("outputs", outputsJson ds)]),
  ("differ", .arr <| r.differ.map fun (m, ks, b) =>
    Json.mkObj [("name", nameJson m), ("outputs", .arr (ks.map .str)), ("blamed", namesJson b)]),
  ("dropped", namesJson r.dropped)]

/-- The arguments of `verify`. -/
structure VerifyArgs where
  manifest? : Option FilePath := none
  report? : Option FilePath := none
  out? : Option FilePath := none
  plant? : Option Name := none
  targets : Array String := #[]

def parseVerifyArgs : List String → VerifyArgs → Except String VerifyArgs
  | [], a => .ok a
  | "--manifest" :: p :: rest, a => parseVerifyArgs rest { a with manifest? := some ⟨p⟩ }
  | "--report" :: p :: rest, a => parseVerifyArgs rest { a with report? := some ⟨p⟩ }
  | "--out" :: p :: rest, a => parseVerifyArgs rest { a with out? := some ⟨p⟩ }
  | "--plant" :: m :: rest, a => do
    let chars := (m.foldl (fun (acc : Array Char) c => acc.push c) #[]).toList
    let some cs := nameComponents chars | .error s!"`--plant` takes a module name, not `{m}`"
    parseVerifyArgs rest { a with plant? := some (cs.foldl Name.mkStr .anonymous) }
  | arg :: rest, a =>
    if arg.startsWith "-" then .error s!"unexpected argument `{arg}`"
    else parseVerifyArgs rest { a with targets := a.targets.push arg }

/-- `lake usage-imports verify` in the workspace `ws` (`INTERFACE.md`, section `verify`): exit 0 when every proposal
holds, 1 when one was dropped, 2 on bad evidence or arguments, a build without the proposals that fails, a build that
does not repeat, or a planted difference not seen. The sources are restored on every exit. -/
def runVerify (ws : Workspace) (args : List String) : IO UInt32 := do
  let a ← IO.ofExcept <| parseVerifyArgs args {}
  let some manifestPath := a.manifest? | throw <| IO.userError "`verify` needs `--manifest <manifest.json>`"
  let some reportPath := a.report? | throw <| IO.userError "`verify` needs `--report <report.json>`"
  let some outPath := a.out? | throw <| IO.userError "`verify` needs `--out <verify.json>`"
  -- The manifest's modules, which the build graph takes besides those the libraries list
  let entries ← IO.ofExcept <| modulesOf "manifest" manifestPath (← readJsonFile "manifest" manifestPath)
  let mut manifestNames : Array Name := #[]
  for e in entries do
    let name ← IO.ofExcept <| (field e "name").bind nameOfJson
    match (e.getObjValD "kind").getStr? with
    | .ok "module" => manifestNames := manifestNames.push name
    | _ => pure ()
  -- The workspace's build graph, from the sources as they are before any edit: every module a build reaches
  let (mods, graph) ← buildGraph ws (manifestNames.qsort nameLt)
  let mut importers : Std.HashMap Name (Array Name) := {}
  for (m, imps) in graph do
    for i in imps do importers := importers.insert i (((importers[i]?).getD #[]).push m)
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
  -- The report's proposals
  let rj ← readJsonFile "report" reportPath
  match (rj.getObjValD "status").getStr? with
  | .ok "clean" | .ok "findings" => pure ()
  | _ => throw <| IO.userError s!"the report {reportPath} is neither clean nor findings"
  let rows ← IO.ofExcept <| (modulesOf "report" reportPath rj).bind (·.mapM Proposal.ofJson)
  if let some p := a.plant? then
    unless rows.any (·.name == p) do throw <| IO.userError s!"`--plant` names {p}, which is not a row of the report"
  -- Each module's source, and the outputs Lake builds for it
  let srcOf : Std.HashMap Name FilePath := mods.foldl (fun m x => m.insert x.name x.leanFile) {}
  let outsOf : Std.HashMap Name (Array (String × FilePath)) :=
    mods.foldl (fun m x => m.insert x.name (outputsOf x)) {}
  let editedAll := (rows.filter fun r => !r.remove.isEmpty || r.replace.isSome || a.plant? == some r.name).map (·.name)
  for m in editedAll do
    unless srcOf.contains m do throw <| IO.userError s!"the workspace has no module {m}, which the report edits"
    unless graph.contains m do throw <| IO.userError s!"the build graph has no module {m}, which the report edits"
  let unionCone := coneOf editedAll
  let cone := mods.filter (unionCone.contains ·.name)
  -- The cone's modules that no other module of the cone imports: built besides the targets, so that every importer of
  -- an edited module is built and compared, whichever library reaches it
  let coneTops := (cone.filter fun m => !((importers[m.name]?).getD #[]).any unionCone.contains).map
    fun m => s!"+{m.name}"
  let mut originals : Std.HashMap Name ByteArray := {}
  for m in editedAll do originals := originals.insert m (← IO.FS.readBinFile ((srcOf[m]?).getD ⟨""⟩))
  let tmp ← IO.FS.createTempDir
  let lake ← IO.appPath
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
  let sourceJson := Json.mkObj [("dir", .str ws.root.dir.toString),
    ("commit", commit?.elim .null .str), ("dirty", .bool dirty)]
  let toolchainJson := Json.mkObj [("githash", .str Lean.githash), ("sysroot", .str install.sysroot.toString),
    ("files", .arr <| toolchainFiles.map fun (p, d) => Json.mkObj [("path", .str p), ("digest", .str d)])]
  -- One build of the targets, the cone deleted first, with no usage cutoff and no artifact cache
  let build : IO UInt32 := do
    for m in cone do
      removeFileIfExists m.traceFile
      m.clearOutputArtifacts
      m.clearOutputHashes
    let child ← IO.Process.spawn {
      cmd := lake.toString, args := #["build"] ++ a.targets ++ coneTops, cwd := some ws.root.dir
      env := #[("LAKE_USAGE_CUTOFF", some "false"), ("LAKE_ARTIFACT_CACHE", some "false")] }
    child.wait
  -- The sources with the plain removals of `plain` and, on top of them, the replacements of `repl`
  let writeSources (plain repl : Array Name) : IO Unit := do
    for r in rows do
      let some orig := originals[r.name]? | continue
      let doPlain := plain.contains r.name
      let doRepl := repl.contains r.name
      let bytes ← if !doPlain && !doRepl then pure orig else do
        let (dropped, adds) := if doRepl then r.replace.getD (#[], #[]) else (#[], #[])
        editSource ((srcOf[r.name]?).getD ⟨""⟩) orig (r.remove ++ dropped) adds (doPlain && a.plant? == some r.name)
      IO.FS.writeBinFile ((srcOf[r.name]?).getD ⟨""⟩) bytes
  let restore : IO Unit := do
    for (m, bytes) in originals do IO.FS.writeBinFile ((srcOf[m]?).getD ⟨""⟩) bytes
  let pathOf (m : Name) (k : String) : FilePath :=
    ((((outsOf[m]?).getD #[]).find? (·.1 == k)).map (·.2)).getD (tmp / "none")
  -- The modules whose outputs differ from `base`, with the kinds that differ, `edited` masked to their headers
  let differsFrom (base snap : Snapshot) (edited : Array Name) (coneNow : Std.HashSet Name) :
      IO (Array (Name × Array String)) := do
    let mut out := #[]
    let mut seen : Std.HashSet Name := {}
    for (m, _) in base.toArray ++ snap.toArray do
      if seen.contains m then continue
      seen := seen.insert m
      let b := (base[m]?).getD #[]
      let s := (snap[m]?).getD #[]
      let mut kinds := #[]
      for (k, d) in b do
        match s.find? (·.1 == k) with
        | none => kinds := kinds.push (if k == "olean" then "missing" else k)
        | some (_, d') =>
          if d != d' then
            let masked ← if edited.contains m && (k == "olean" || k == "ilean" || k == "c") then
                sameButHeader m k (tmp / "base" / s!"{m}.{k}") (pathOf m k) tmp
              else pure false
            unless masked do kinds := kinds.push k
      for (k, _) in s do
        unless b.any (·.1 == k) do kinds := kinds.push k
      if coneNow.contains m && !s.any (·.1 == "olean") && !kinds.contains "missing" then kinds := kinds.push "missing"
      unless kinds.isEmpty do out := out.push (m, kinds)
    return out
  -- Of the modules that differ, those none of whose closure differs: each blames itself, when it is one of the
  -- candidates, else the candidates of its closure, or every candidate when it is outside the manifest
  let blame (differ : Array (Name × Array String)) (candidates : Array Name) :
      Array (Name × Array String × Array Name) :=
    let differing := differ.map (·.1)
    differ.map fun (d, ks) =>
      if !graph.contains d then (d, ks, candidates)
      else
        let cl := closureOf d
        if differing.any fun e => e != d && cl.contains e then (d, ks, #[])
        else if candidates.contains d then (d, ks, #[d])
        else (d, ks, candidates.filter cl.contains)
  let mut rounds : Array Round := #[]
  -- Why each module's plain removals, or its replacement, were dropped
  let mut whyPlain : Std.HashMap Name String := {}
  let mut whyRepl : Std.HashMap Name String := {}
  let mut baseJson := Json.null
  let mut plantSeen : Option (Array String) := none
  let mut determinism : UInt32 × Array (Name × Array String) := (0, #[])
  try
    restore
    let rc0 ← build
    if rc0 != 0 then throw <| IO.userError s!"the build without the proposals fails (exit {rc0})"
    let (base, cache0) ← snapshot mods {}
    baseJson := Json.mkObj [("build", toJson rc0.toNat), ("modules", .arr <| mods.filterMap fun m =>
      (base[m.name]?).map fun ds => Json.mkObj [("name", nameJson m.name), ("outputs", outputsJson ds)])]
    IO.FS.createDirAll (tmp / "base")
    for m in editedAll do
      unless ((base[m]?).getD #[]).any (·.1 == "olean") do
        throw <| IO.userError s!"the build did not build {m}, which the report edits: name targets that build it"
      for k in #["olean", "ilean", "c"] do
        let p := pathOf m k
        if ← p.pathExists then IO.FS.writeBinFile (tmp / "base" / s!"{m}.{k}") (← IO.FS.readBinFile p)
    let mut cache := cache0
    -- Rounds: the plain removals first, then the replacements on top of those that hold
    let mut plain := (rows.filter fun r => !r.remove.isEmpty || a.plant? == some r.name).map (·.name)
    let mut repl : Array Name := #[]
    let mut kind := "removals"
    repeat
      let candidates := if kind == "removals" then plain else repl
      if candidates.isEmpty then
        if kind == "removals" then
          kind := "replacements"
          repl := (rows.filter fun r => r.replace.isSome && !whyPlain.contains r.name).map (·.name)
          continue
        else break
      writeSources plain repl
      let rc ← build
      let (snap, c) ← snapshot mods cache
      cache := c
      let editedNow := plain ++ repl.filter (!plain.contains ·)
      let coneNow := coneOf editedNow
      let differ ← differsFrom base snap editedNow coneNow
      let built := (mods.filter (coneNow.contains ·.name)).filterMap fun m => (snap[m.name]?).map (m.name, ·)
      if let some p := a.plant? then
        if rounds.isEmpty then plantSeen := some (((differ.find? (·.1 == p)).map (·.2)).getD #[])
      if rc == 0 && differ.isEmpty then
        rounds := rounds.push { kind, edited := editedNow, build := rc, built }
        if kind == "removals" then
          kind := "replacements"
          repl := (rows.filter fun r => r.replace.isSome && !whyPlain.contains r.name).map (·.name)
          continue
        else break
      let blamed := blame differ candidates
      let mut drop := blamed.foldl (init := #[]) fun acc (_, _, bs) => bs.foldl (init := acc) fun acc b =>
        if acc.contains b then acc else acc.push b
      if drop.isEmpty then drop := candidates
      let n := rounds.size + 1
      for d in drop do
        let reason := match blamed.find? fun (_, _, bs) => bs.contains d with
          | some (m, ks, _) => s!"round {n}: the outputs of {m} differ ({", ".intercalate ks.toList})"
          | none => s!"round {n}: the build failed (exit {rc}) with no output that differs"
        if kind == "removals" then
          unless whyPlain.contains d do whyPlain := whyPlain.insert d reason
        else
          unless whyRepl.contains d do whyRepl := whyRepl.insert d reason
      rounds := rounds.push { kind, edited := editedNow, build := rc, built, differ := blamed, dropped := drop }
      if kind == "removals" then plain := plain.filter (!drop.contains ·)
      else repl := repl.filter (!drop.contains ·)
    -- The determinism control: the original sources, the cone built again, every output as in the baseline
    restore
    let rc ← build
    let (snap, _) ← snapshot mods cache
    determinism := (rc, ← differsFrom base snap #[] unionCone)
  finally
    restore
    IO.FS.removeDirAll tmp
  let rowsJson := rows.map fun r =>
    let remove := if r.remove.isEmpty then "none" else if whyPlain.contains r.name then "dropped" else "verified"
    let replace := if r.replace.isNone then "none"
      else if whyPlain.contains r.name || whyRepl.contains r.name then "dropped" else "verified"
    Json.mkObj [("name", nameJson r.name), ("remove", .str remove), ("replace", .str replace),
      ("dropped", ((whyPlain[r.name]?) <|> (whyRepl[r.name]?)).elim .null .str)]
  let mut errors : Array Problem := #[]
  if determinism.1 != 0 || !determinism.2.isEmpty then
    errors := errors.push { module? := none, reason := s!"the build without the proposals does not repeat: its \
      exit is {determinism.1} and {determinism.2.size} modules differ from the first one" }
  let mut plantJson := Json.null
  if let some p := a.plant? then
    let ks := plantSeen.getD #[]
    let detected := !ks.isEmpty && whyPlain.contains p
    plantJson := Json.mkObj [("module", nameJson p), ("detected", toJson detected), ("outputs", .arr (ks.map .str))]
    unless detected do
      errors := errors.push (.of p "the comparison did not see the declaration planted in it")
  let status :=
    if !errors.isEmpty then "invalid" else if whyPlain.isEmpty && whyRepl.isEmpty then "verified" else "dropped"
  let v := Json.mkObj [
    ("version", toJson 1), ("status", .str status), ("githash", .str Lean.githash),
    ("source", sourceJson), ("toolchain", toolchainJson),
    ("targets", .arr (a.targets.map .str)), ("baseline", baseJson),
    ("rounds", .arr (rounds.map (·.json))),
    ("rows", .arr rowsJson),
    ("determinism", Json.mkObj [("build", toJson determinism.1.toNat),
      ("differ", .arr <| determinism.2.map fun (m, ks) =>
        Json.mkObj [("name", nameJson m), ("outputs", .arr (ks.map .str))])]),
    ("plant", plantJson),
    ("errors", .arr (errors.map (·.toJson)))]
  IO.FS.writeFile outPath (v.compress ++ "\n")
  for e in errors do IO.eprintln s!"usage-imports verify: {e.module?.getD .anonymous}: {e.reason}"
  for r in rows do
    if let some reason := (whyPlain[r.name]?) <|> (whyRepl[r.name]?) then
      IO.eprintln s!"usage-imports verify: {r.name}: dropped: {reason}"
  return if status == "invalid" then 2 else if status == "dropped" then 1 else 0

/-- Runs `lake usage-imports verify <args>` in the workspace `ws` and returns its exit code. Any error of the command
itself (an argument, an unreadable or malformed file, a failed build without the proposals) is exit 2. -/
public def verify (ws : Workspace) (args : List String) : IO UInt32 := do
  try runVerify ws args
  catch e =>
    IO.eprintln s!"error: lake usage-imports verify: {e}"
    return 2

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
    | cmd :: _ => throw <| IO.userError s!"unknown subcommand `{cmd}`; expected `project`, `analyze` or `verify`"
    | [] => throw <| IO.userError "expected `project`, `analyze` or `verify`"
  catch e =>
    IO.eprintln s!"error: lake usage-imports: {e}"
    return 2

end Lake.UsageImports
