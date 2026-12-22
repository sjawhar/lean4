/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Init.System.IO
import Lake.Build.UsageCutoff
import Lake.Build.UsagePack
import Lake.Config.InstallPath
import Lake.Util.Sha256
import Lean.Data.Json
import Lean.Environment
import Lean.Util.ModuleUsage
import Lean.PrivateName
import Lean.Util.Path
import Std.Data.HashMap
import Std.Data.HashSet
import Init.Data.String.TakeDrop

/-! # `lake usage-imports`: an import minimizer from usage-cutoff records

`project` turns the `.usage` and `.resolved` records of one chunk of modules into read sets, each bound to the digests
the compile's `DIGESTS` gives for its records; `analyze` decides, over all read sets and the header graph, which imports
each analyzed legacy module can drop and which imports replace them. `INTERFACE.md` at the repository root is the
contract of both: the files, the exit codes and the rule.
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

/-- A projected module: its read set's scalar fields, and its name-valued fields (`lists`, `pairs`, `named`, and those
of `provides`), which the read-sets file writes as indices into its table of names (`INTERFACE.md`, Revision 9). -/
structure Projected where
  name : Name
  fields : List (String × Json)
  lists : List (String × Array Name)
  pairs : List (String × Array (Name × Name))
  provLists : List (String × Array Name)
  provPairs : List (String × Array (Name × Name))
  /-- Each name read by name that more than one module provides, with those modules (`namedOf`). -/
  named : Array (Name × Array Name)

/-- The names a record read by name that more than one module of its closure provides, each with those modules, sorted
(`INTERFACE.md`, Revision 17): a name the record lists under several declaring modules (`found`, `used`: a kernel
constant that several imports declare, whose copy the import order picks), and a name another module gives a non-local
attribute (`namedProviders`), with its declaring modules. -/
def namedOf (u : UsageSidecar) : Array (Name × Array Name) := Id.run do
  let add (m : NameMap (Array Name)) (n mod : Name) : NameMap (Array Name) :=
    m.alter n fun ms? => let ms := ms?.getD #[]; some (if ms.contains mod then ms else ms.push mod)
  let mut decl : NameMap (Array Name) := {}
  for (mod, n, _) in u.found do decl := add decl n mod
  for (mod, cs) in u.used do
    for (n, _) in cs do decl := add decl n mod
  let mut out : NameMap (Array Name) := decl.foldl (init := {}) fun o n ms => if ms.size ≥ 2 then o.insert n ms else o
  for (n, gs) in u.namedProviders do
    out := out.insert n (gs.foldl (init := (decl.find? n).getD #[]) fun ms g => if ms.contains g then ms else ms.push g)
  return (out.toArray.map fun (n, ms) => (n, ms.qsort Name.quickLt)).qsort (Name.quickLt ·.1 ·.1)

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
  -- A read that only an import itself made (`importBookkeeping`: the header's deprecation check, the emitters'
  -- per-import initializer calls) goes with the import, so it is no need of the module; a read of the same pair by the
  -- compile's own code is not listed there, and stays a read
  let bookkeeping : Std.HashSet (Name × Name) := u.importBookkeeping.foldl (·.insert ·) {}
  let mut reads : Std.HashSet Name := {}
  for (m, _) in u.used do reads := reads.insert m
  for (m, _, _) in u.found do reads := reads.insert m
  for (_, m, _, _) in u.readDecls do reads := reads.insert m
  for (e, m, _) in u.readModules do
    unless bookkeeping.contains (e, m) do reads := reads.insert m
  for (m, _) in u.readHeaders do reads := reads.insert m
  for m in u.extra do reads := reads.insert m
  for m? in table.modules do
    if let some m := m? then reads := reads.insert m
  reads := reads.erase row.name
  let keeps ← row.verdictKeeps usageDigest resolvedDigest digestsDigest?
  let mut imports : Array Name := #[]
  for (m, _) in u.importedClosures do imports := imports.push m
  let incomplete? := incompleteness? u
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
      ("classes", u.readInstances.map (·.1)), ("orderedClasses", u.instanceOrderReads)]
    pairs := [("scopes", u.readScopes.map fun (e, ns, _) => (e, ns))]
    provLists := [("states", u.extMods.map (·.1)), ("classes", u.extInsts.map (·.1))]
    provPairs := [("scopes", u.extScopes.map fun (e, ns, _) => (e, ns))]
    named := namedOf u }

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
    for (n, ms) in p.named do
      all := ms.foldl (·.insert ·) (all.insert n)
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
  let namedIds (ns : Array (Name × Array Name)) : Json :=
    .arr ((ns.map fun (n, ms) => (index[n]!, ms)).qsort (·.1 < ·.1) |>.map fun (k, ms) => .arr #[toJson k, ids ms])
  let sets := projected.map fun p =>
    Json.mkObj (p.fields ++ p.lists.map (fun (k, ns) => (k, ids ns)) ++ p.pairs.map (fun (k, ps) => (k, pairIds ps)) ++
      [("named", namedIds p.named),
       ("provides", Json.mkObj (p.provLists.map (fun (k, ns) => (k, ids ns)) ++
        p.provPairs.map (fun (k, ps) => (k, pairIds ps))))])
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
  /-- The classes read whose global instances reached the compile's code in their order (`instanceOrderReads`); every
  class read when the read set predates the field. -/
  orderedClasses : Array Name
  provStates : Array Name
  provScopes : Array (Name × Name)
  provClasses : Array Name
  /-- The imported modules whose header the compile read (`readHeaders`): their imports must not change. -/
  headers : Array Name
  /-- Each name read by name that more than one module provides, with those modules (`namedOf`): they stay in reach,
  and in their order. -/
  named : Array (Name × Array Name)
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
  -- A read set of an older projection has no `orderedClasses`: every class read stays ordered
  let orderedClasses ← match j.getObjValD "orderedClasses" with
    | .null => ids j "classes"
    | _ => ids j "orderedClasses"
  -- Required: without it the tool cannot tell how many modules provide a name read by name, so it refuses the read set
  let .ok namedRows := (← field j "named").getArr? | throw "its read set's `named` is not an array"
  let named ← namedRows.mapM fun p => do
    let .ok #[n, ms] := p.getArr? | throw s!"its read set holds {p.compress} where it takes a name and its providers"
    let .ok ms := ms.getArr? | throw s!"its read set holds {p.compress} where it takes a name and its providers"
    return (← nm false n, ← ms.mapM (nm false))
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
    orderedClasses
    provStates := ← ids provides "states"
    provScopes := ← pairs provides "scopes"
    provClasses := ← ids provides "classes"
    headers := ← ids j "headers"
    named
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
  remove : Array Name := #[]
  add : Array (Name × Array Name) := #[]
  /-- Each kept import, the module it carries, why, and the consumer that reads it, for `consumer`. -/
  keep : Array (Name × Name × String × Option Name) := #[]
  /-- Each import the manifest pins, with its reason. -/
  pinned : Array (Name × String) := #[]
  /-- Why the module's record may miss a read, if it may: the module then counts as reading its whole closure. -/
  incomplete : Option String := none
  /-- Why none of the module's imports may change, if none may: its header is read, or its edit would change the
  order of the providers of something a module reads. -/
  unchanged : Option String := none
  deriving Inhabited

def ReportRow.toJson (r : ReportRow) : Json :=
  Json.mkObj [
    ("name", nameJson r.name), ("status", .str r.status),
    ("remove", namesJson r.remove),
    ("add", .arr <| r.add.map fun (a, rs) => Json.mkObj [("import", nameJson a), ("replaces", namesJson rs)]),
    ("keep", .arr <| r.keep.map fun (i, c, why, consumer?) => Json.mkObj [
      ("import", nameJson i), ("carries", nameJson c), ("why", .str why),
      ("consumer", consumer?.elim .null nameJson)]),
    ("pinned", .arr <| r.pinned.map fun (i, reason) => Json.mkObj [("import", nameJson i), ("reason", .str reason)]),
    ("incomplete", r.incomplete.elim .null .str),
    ("unchanged", r.unchanged.elim .null .str)]

/-- How the removals of a module are judged against what its imports still reach. `joint` judges the set of all its
removals together, the rule; `alone` judges each removal against the module's other original imports (only the
removal control of the usageImports test uses it, to show that the test sees the difference). -/
inductive Judge | joint | alone

/-- The result of an analysis: the rows of the analyzed modules, and the problems that make it invalid. -/
structure Analysis where
  rows : Array ReportRow := #[]
  problems : Array Problem := #[]

/-- The extensions whose scoped reads cannot observe the order of the modules that provide the scope: a scoped read
of `namespacesExt` looks one namespace up (`isNamespace`, `registerNamespace`, src/Lean/Namespace.lean:64-75), and the
entry it finds joins its providers' commutatively, a namespace being public when any provider makes it public (:41-46).
A read of its whole state is not exempt: `getNamespaces` (:77-79) enumerates the imported hash map, whose order within
a bucket is the providers' order. -/
def orderFreeScopes : Array Name := #[`Lean.namespacesExt]

def orderFreeScope (ext : Name) : Bool := orderFreeScopes.contains (privateToUserName ext)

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
      for (k, ms) in rs.named do
        for m in ms do
          unless (index[m]?.map clo[i]!.get).getD false do
            problems := problems.push (.of nd.name s!"its record names {m} a provider of {k}, which is not in its closure")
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
    -- Each module that provides a name read by name stays in reach
    for (_, ms) in rs.named do
      for m in ms do r := r.set index[m]!
    recs := recs.set! i (some r)
    -- What the module exports must stay in its reach as what it read does (`INTERFACE.md`, Revision 8)
    let exported := nodes[i]!.exports.foldl (init := Bits.zeros n) fun b m => b.set index[m]!
    needs := needs.set! i (some ((r.union exported).unionInter tcBits c))
  -- One pass, importers first
  let reachOf (xs : Array Nat) : Bits := xs.foldl (init := Bits.zeros n) fun b x => (b.union clo[x]!).set x
  let antichain (req seed : Bits) : Array Nat := Id.run do
    let mut covered := seed
    let mut out := #[]
    for r in req.toArrayDesc do
      if covered.get r then continue
      out := out.push r
      covered := (covered.union clo[r]!).set r
    return out
  let initIdx? := index[`Init]?
  -- The analyzed modules none of whose imports may change, with why (`INTERFACE.md`, Revision 11): one whose header
  -- a module of the manifest read, and, as the order check below finds them, one whose edit would change the order of
  -- the providers of something a module reads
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
  let toImport (imp : Imp) : Lean.Import :=
    { module := imp.module, importAll := imp.all, isExported := imp.isPublic, isMeta := imp.isMeta }
  -- Each module's header, as `importModulesDescribed` reads it (one part per level, so a module-system file's private part
  -- is there too), given its imports
  let stubOf (k : Nat) (imps : Array Imp) : Array Lean.ModuleData :=
    let md : Lean.ModuleData := { (default : Lean.ModuleData) with
      isModule := nodes[k]!.isModule, imports := imps.map toImport }
    #[md, md, md]
  let origStubs := (Array.range n).map fun k => stubOf k nodes[k]!.imports
  -- The order in which Lean discovers the modules that `roots` reach, given each module's header: Lean's import
  -- discovery (`importModulesDescribed`, `importModulesCore`'s over a described header graph) at a legacy root's level
  let discovery (stubs : Array (Array Lean.ModuleData)) (roots : Array Imp) : IO (Array Name) := do
    let reader (i : Lean.Import) : IO (Array Lean.ModuleData) :=
      return (index[i.module]?.map (stubs[·]!)).getD #[]
    let ((), s) ← (Lean.importModulesDescribed (roots.map toImport) reader).run
    return s.discoveryOrder
  let mut props : Array (Option Bits) := Array.replicate n none
  let mut origins : Array (Std.HashMap Nat Nat) := Array.replicate n {}
  let mut finals : Array (Array Nat) := deps
  let mut rows : Std.HashMap Nat ReportRow := {}
  let mut internal : Array Problem := #[]
  -- Each reader's discovery order in the original graph, which no round changes
  let mut beforeOrders : Std.HashMap Nat (Array Name) := {}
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
        let mut fixed := imps.filter fun x => some x == initIdx? || pinnedIdx.contains x
        let mut target := if frozenWhy?.isSome then imps else antichain req (reachOf fixed)
        if let some init := initIdx? then
          if frozenWhy?.isNone && target.contains init && !imps.contains init then
            fixed := fixed ++ imps.filter fun x => clo[x]!.get init
            target := antichain req (reachOf fixed)
        let remove := imps.filter fun x => !fixed.contains x && !target.contains x
        let kept := imps.filter fun x => fixed.contains x || target.contains x
        let lost := match judge with
          | .joint => req.diff (reachOf kept)
          | .alone => remove.foldl (init := Bits.zeros n) fun b x =>
              b.union (req.diff (reachOf (imps.filter (· != x))))
        let add := antichain lost (Bits.zeros n)
        final := kept ++ add
        let recI := recs[i]!.getD (Bits.zeros n)
        let incomplete? := readSets[i]!.bind fun rs => if rs.complete then none else some rs.incomplete
        let keep : Array (Name × Name × String × Option Name) := (kept.filter (!fixed.contains ·)).map fun a =>
          let nm := nodes[a]!.name
          if frozenWhy?.isSome then (nm, nm, "unchanged", none)
          else if recI.get a then (nm, nm, "read", none)
          else if nodes[i]!.exports.contains nm then (nm, nm, "exported", none)
          else if (props[i]!.map (·.get a)).getD false then
            (nm, nm, "consumer", some nodes[(origins[i]![a]?).getD i]!.name)
          else (nm, nm, "unrecorded", none)
        let addRows := (add.map fun a => (nodes[a]!.name,
            (remove.filter fun x => clo[x]!.get a).map (nodes[·]!.name))).qsort fun x y => nameLt x.1 y.1
        rows := rows.insert i {
          name := nodes[i]!.name
          status := if remove.isEmpty && add.isEmpty then "clean" else "findings"
          remove := remove.map (nodes[·]!.name)
          add := addRows
          keep
          pinned := nodes[i]!.pins
          incomplete := incomplete?
          unchanged := frozenWhy? }
      finals := finals.set! i final
      -- Each member of `req` that is not an import is reached through one; a mutable carrier must keep it
      let carriers := final.filter (!mutable[·]!) ++ final.filter (mutable[·]!)
      let recI := recs[i]!.getD (Bits.zeros n)
      for r in req.toArrayDesc do
        if final.contains r then continue
        match carriers.find? (clo[·]!.get r) with
        | none =>
          internal := internal.push
            (.of nodes[i]!.name s!"internal: no proposed import of it reaches {nodes[r]!.name}, which it needs")
        | some a =>
          if mutable[a]! then
            props := props.modify a fun p? => some ((p?.getD (Bits.zeros n)).set r)
            unless nodes[r]!.toolchain || origins[a]!.contains r do
              let o := if recI.get r then i else (origins[i]![r]?).getD i
              origins := origins.modify a (·.insert r o)
    -- The order of the providers of everything a module reads in order (instances, scoped entries, whole states) must
    -- be the same in the edited graph as in the original one; an edit that changes one is refused, and the plan made
    -- again without it. Each round freezes at least one more module, so the rounds end.
    let changed : Array Bool := (Array.range n).map fun j =>
      analyzed j && !(finals[j]!.all deps[j]!.contains && deps[j]!.all finals[j]!.contains)
    unless changed.any id do break
    let changedBits := (Array.range n).foldl (init := Bits.zeros n) fun b j => if changed[j]! then b.set j else b
    -- An added import goes after the module's remaining imports, in name order (`INTERFACE.md`, the rule)
    let finalImps (j : Nat) : Array Imp :=
      if !changed[j]! then nodes[j]!.imports else
      let kept := nodes[j]!.imports.filter fun imp => finals[j]!.contains index[imp.module]!
      let added := (finals[j]!.filter (!deps[j]!.contains ·)).map (nodes[·]!.name) |>.qsort nameLt
      kept ++ added.map fun m => { module := m, all := false, isPublic := true, isMeta := false }
    let finalStubs := (Array.range n).map fun k => if changed[k]! then stubOf k (finalImps k) else origStubs[k]!
    -- Whether `s` has two members or more: an order of fewer cannot change
    let several (s : Bits) : Bool := Id.run do
      let mut seen := 0
      for k in [0:s.data.size] do
        let v := s.data.get! k
        if v != 0 then
          seen := seen + (if v &&& (v - 1) != 0 then 2 else 1)
          if seen ≥ 2 then return true
      return false
    let mut violations : Array (Nat × String × Array Nat) := #[]
    for j in [0:n] do
      let some rs := readSets[j]! | continue
      unless isLegacy j && (changed[j]! || clo[j]!.meets changedBits) do continue
      let c := clo[j]!
      let keyed : Array (String × Bits) :=
        (rs.orderedClasses.filterMap fun k => (provClasses[k]?).map fun p => (s!"the instances of {k}", p)) ++
        (rs.scopes.filterMap fun (e, ns) => if orderFreeScope e then none else
          (provScopes[(e, ns)]?).map fun p => (s!"the entries of {e} scoped to {ns}", p)) ++
        (rs.states.filterMap fun e => (provStates[e]?).map fun p => (s!"the state of {e}", p)) ++
        (rs.named.map fun (k, ms) =>
          (s!"the providers of {k}", ms.foldl (init := Bits.zeros n) fun b m => b.set index[m]!))
      let keyed := keyed.filterMap fun (what, p) =>
        let q := (Bits.zeros n).unionInter p c
        if several q then some (what, q) else none
      if keyed.isEmpty then continue
      if !beforeOrders.contains j then
        beforeOrders := beforeOrders.insert j (← discovery origStubs nodes[j]!.imports)
      let before := beforeOrders[j]!
      let after ← discovery finalStubs (finalImps j)
      for (what, q) in keyed do
        let inQ (m : Name) : Bool := (index[m]?.map q.get).getD false
        let bf := before.filter inQ
        let af := after.filter inQ
        unless bf == af do
          -- The first two providers whose places differ: only an edited edge that reaches one of them can move them
          let first := ((List.range (max bf.size af.size)).find? fun k => bf[k]? != af[k]?).getD 0
          let moved := (#[bf[first]?, af[first]?].filterMap id).filterMap (index[·]?)
          violations := violations.push (j, what, moved)
          break
    if violations.isEmpty then break
    for (j, what, moved) in violations do
      let inClosure := (clo[j]!.set j).toArrayDesc.filter (changed[·]!)
      let edits (k : Nat) : Array Nat :=
        deps[k]!.filter (!finals[k]!.contains ·) ++ finals[k]!.filter (!deps[k]!.contains ·)
      let culprits := inClosure.filter fun k =>
        (edits k).any fun x => moved.any fun p => x == p || clo[x]!.get p
      for k in if culprits.isEmpty then inClosure else culprits do
        if !frozen.contains k then
          frozen := frozen.insert k s!"its edit would change the order of {what}, which {nodes[j]!.name} reads"
  -- Every need again, in the final graph
  let mut fclo : Array Bits := #[]
  for j in [0:n] do
    if mutable[j]! then
      let mut c := Bits.zeros n
      for d in finals[j]! do c := (c.union fclo[d]!).set d
      fclo := fclo.push c
    else
      fclo := fclo.push clo[j]!
  for j in [0:n] do
    let some need := needs[j]! | continue
    let lost := need.diff fclo[j]!
    if let some r := lost.toArrayDesc[0]? then
      internal := internal.push
        (.of nodes[j]!.name s!"internal: the proposed imports lose {nodes[r]!.name}, which it needs")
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
      for (x, replaces) in r.add do
        IO.eprintln s!"usage-imports analyze: {r.name}: add import {x} (in place of {replaces.toList})"
  return match status with
    | "invalid" => 2
    | "findings" => if reportOnly then 0 else 1
    | _ => 0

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
    | cmd :: _ => throw <| IO.userError s!"unknown subcommand `{cmd}`; expected `project` or `analyze`"
    | [] => throw <| IO.userError "expected `project` or `analyze`"
  catch e =>
    IO.eprintln s!"error: lake usage-imports: {e}"
    return 2

end Lake.UsageImports
