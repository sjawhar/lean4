import Lake.Build.Usage.SelfCheck
import Lake.Build.ModuleReads
import Lean.Util.ToolchainDigest

/-!
`decide`'s steps (C5) on a synthetic workspace: a root `M` that imports `A`, with `A`'s `.olean` and record on disk,
and a local store. Each case changes one thing and checks the rule the decision gives, so that every rule is seen to
fire and the case it guards against is seen to keep without the change. Each case decides a second time through a
corpus (`World.corpus`) with the files it covers removed, as the replay decides, and checks that the verdict is the
same.
-/

open Lean Lean.ModuleUsage Lake Lake.Usage System

def bytesOfHex (s : String) : ByteArray := Id.run do
  let digit (c : Char) : UInt8 := if c.isDigit then (c.toNat - '0'.toNat).toUInt8 else (c.toNat - 'a'.toNat + 10).toUInt8
  let cs := s.toList.toArray
  let mut out := ByteArray.empty
  for i in [0:cs.size / 2] do
    out := out.push (digit cs[2 * i]! * 16 + digit cs[2 * i + 1]!)
  return out

/-- `A`'s import artifacts in `dir`: its `.olean` and its record. -/
def artsOf (dir : FilePath) : NameMap ImportArtifacts :=
  ({} : NameMap ImportArtifacts).insert `A
    {toArrays := #[#[dir / "A.olean"]], contrib? := some (dir / "A.qcontrib"), origin? := some .workspace}

def specOf (dir : FilePath) (contribSha : Sha256) (imports : Array Import) : CompileSpec := {
  module := `M, sourcePath := dir / "M.lean", sourceName := "./M.lean"
  source := {sha256 := sha256Bytes "source".toUTF8, size := 6}
  isModule := false, isPrelude := true, precompile := false, imports
  setup := {name := `M, importArts := artsOf dir}
  leanPath := #[], leanFlags := #[], env := #[], plugins := #[], dynlibs := #[]
  compilerDigest := sha256Bytes "compiler".toUTF8, coreContribDigest := sha256Bytes "core".toUTF8
  toolchainGithash := "g", toolchainDigest := "", release := ""
  toolchainRoot := dir / "toolchain", runtimeDigest := some (sha256Bytes "runtime".toUTF8), platform := "test"
  contribDigests := ({} : NameMap Sha256).insert `A contribSha }

/-- A toolchain at `root` that the one admission (`Lean.Toolchain.admitPinned`, `Admission.ofStart`) admits: a manifest
that lists no file, and a `.verified` file (format 2) holding the manifest's stamp and the SHA-256 of its bytes,
written after it (`admitPinned` takes it as it is). -/
def admittedToolchain (root : FilePath) : IO Unit := do
  IO.FS.createDirAll (root / "lib" / "lean")
  let manifest := s!"{Lean.Toolchain.manifestHeader}\ngithash\t-\ndigest\t{"".pushn '0' 64}\n"
  IO.FS.writeFile (root / Lean.Toolchain.manifestFile) manifest
  let some stamp ← Lean.Toolchain.stampOf (root / Lean.Toolchain.manifestFile)
    | throw <| IO.userError "the fixture's manifest has no stamp"
  let sha := Lean.Toolchain.hex (Lean.Toolchain.bytesSha256 manifest.toUTF8)
  IO.FS.writeFile (root / Lean.Toolchain.verifiedFile)
    s!"{Lean.Toolchain.verifiedHeader}\n{stamp}\t{Lean.Toolchain.manifestFile}\t{sha}\n"

structure World where
  dir : FilePath
  spec : CompileSpec
  store : Store

/-- `A`'s record, outside the module system, binding its `.olean`; `edit` changes it before it is written. The world's
toolchain is admitted (`admittedToolchain`). -/
def mkWorld (dir : FilePath) (edit : Contrib → Contrib := id) (imports : Array Import := #[{module := `A}]) :
    IO World := do
  admittedToolchain (dir / "toolchain")
  let olean := "A olean".toUTF8
  IO.FS.writeBinFile (dir / "A.olean") olean
  let c := edit {module := `A, isModule := false, isPrelude := true, imports := #[], outputs := #[("olean", sha256 olean)]}
  let bytes := (c.withViews #[.plain]).encode
  IO.FS.writeBinFile (dir / "A.qcontrib") bytes
  return {dir, spec := specOf dir (sha256Bytes bytes) imports, store := ← Store.ofDir (dir / "store") dir}

/-- The trace of `w`'s compile, with no question; its compile loaded nothing through the search path (`searchFree`). -/
def World.trace (w : World) : Trace := {
  module := `M, identity := bytesOfHex (compileIdentity w.spec).hex, githash := "g"
  runtimeDigest := w.spec.runtimeDigest.map (bytesOfHex ·.hex), searchFree := true, questions := #[] }

/-- `w.trace` asking `questions`, each from one `exact` site: the decision never reads a question's classes, but the
record holds one class list per question. -/
def World.asking (w : World) (questions : Array (Question × Digest)) : Trace :=
  {w.trace with questions, classes := questions.map fun _ => #[.exact]}

/-- What `w`'s closure answers to `q` now, as a fresh compile of `w` would record it. -/
def World.answer (w : World) (q : Question) : IO Digest := do
  let failure ← IO.mkRef none
  let closure ← Closure.ofSetup w.spec.setup (contribSource w.spec w.store failure) w.spec.imports w.spec.isModule
  let exact? := ((← w.store.memo.toolchainExact w.spec.toolchainRoot).toOption).getD fun _ => none
  let a ← Answerer.ofClosure closure w.spec.toolchainGithash w.store.memo exact?
  return (← a.answer q).digest

/-- Writes an entry of `w`'s compile whose trace has the bytes `traceBytes` (by default `t`'s); `stamp` keeps
entries apart; `closure?` is the closure record it holds for the delta. -/
def World.addEntry (w : World) (t : Trace) (stamp : Nat := 0) (traceBytes? : Option ByteArray := none)
    (reads : Option Sha256 := none) (closure? : Option ClosureRecord := none) : IO EntryName := do
  let trace ← w.store.putBytes (traceBytes?.getD t.encode)
  let entry : Entry := {
    module := `M, identity := compileIdentity w.spec, trace, contrib := ← w.store.putBytes "M record".toUTF8
    reads, times := none, commands := none
    outputs := outputParts.map fun p => (p, if p == "olean" then some (sha256Bytes "M olean".toUTF8) else none)
    toolchain := "g", compiler := w.spec.compilerDigest, writer := "lake", commit := none
    createdAt := s!"2026-12-24T00:00:{stamp}Z", closure := closure? }
  w.store.write entry

/-- The closure of `w`'s compile as a decision reads it, with its `outside` digest. -/
def World.closure (w : World) : IO (Closure × Option Digest) := do
  let failure ← IO.mkRef none
  let c ← Closure.ofSetup w.spec.setup (contribSource w.spec w.store failure) w.spec.imports w.spec.isModule
  let exact? := ((← w.store.memo.toolchainExact w.spec.toolchainRoot).toOption).getD fun _ => none
  return (c, c.outside? exact?)

/-- A distinct nonzero digest per `n`. -/
def dig (n : Nat) : Digest := ⟨0x5eed, n.toUInt64 + 1⟩

/-- A constant row of `A`'s record (a non-module file's, view `plain`), with the digest of `n`. -/
def row (name : Name) (n : Nat) : ConstRow := {view := .plain, name, kinds := 1, semantic := dig n, exact := dig n}

/-- Puts `checks` into the store as an entry's `reads` blob (`ReadCheck.toJsonSet`). -/
def World.putChecks (w : World) (checks : Array ReadCheck) : IO Sha256 :=
  w.store.putBytes (canonicalJson (ReadCheck.toJsonSet checks)).toUTF8

/-- Writes `bytes` at `rel` under `dir`, and returns the check that the bytes there are these. -/
def checkedFile (dir : FilePath) (root rel : String) (bytes : String) : IO ReadCheck := do
  let path := dir / rel
  if let some p := path.parent then IO.FS.createDirAll p
  IO.FS.writeFile path bytes
  return {path := s!"{root}:{rel}", op := "read", expect := s!"sha256:{(sha256Bytes bytes.toUTF8).hex}"}

/-- The digest of every part `importArts` names in `w`, and the outcome of every file check of every entry of `w`'s
identity, read from disk now, as a replay's corpus holds them; with the files it covers. -/
def World.corpus (w : World) : IO (DecideFiles × Array FilePath) := do
  let mut parts : Std.HashMap String Sha256 := {}
  let mut covered := #[]
  for (_, arts) in w.spec.setup.importArts do
    for f? in #[arts.olean?, arts.oleanServer?, arts.oleanPrivate?, arts.irSig?, arts.ir?] do
      let some f := f? | continue
      if ← f.pathExists then
        parts := parts.insert f.toString (← sha256File f)
        covered := covered.push f
  let roots := w.store.readRoots w.spec
  let mut seen : Std.HashMap String (Option String) := {}
  let names := match ← w.store.lookup (compileIdentity w.spec) with | .ok ns => ns | .error _ => #[]
  for name in names do
    let .ok entry ← w.store.readEntry name | continue
    let some h := entry.reads | continue
    let .ok bytes ← w.store.readBlob h | continue
    let .ok checks := (String.fromUTF8? bytes).elim (.error "not UTF-8") Json.parse >>= ReadCheck.fromJsonSet?
      | continue
    for c in checks do
      seen := seen.insert s!"{c.path} {c.op} {c.expect}" (← c.check roots)
      covered := covered.push (c.file roots)
  let files : DecideFiles := {
    partSha256 := fun _ path => match parts[path.toString]? with
      | some h => pure h
      | none => throw <| IO.userError s!"{path} is not in the corpus"
    realPath := fun path => pure path
    check := fun _ c => pure (seen.getD s!"{c.path} {c.op} {c.expect}" (some "not in the corpus")) }
  return (files, covered)

def ruleOf : Verdict → String
  | .keep _ => "keep"
  | .compile r => r.rule.label

def sameVerdict : Verdict → Verdict → Bool
  | .keep a, .keep b => a == b
  | .compile a, .compile b => a.rule == b.rule
  | _, _ => false

def check (failures : IO.Ref (Array String)) (ok : Bool) (what : String) : IO Unit := do
  if ok then IO.println s!"ok: {what}" else
    IO.println s!"FAIL: {what}"
    failures.modify (·.push what)

/-- Runs `setup` in a fresh directory, admits the toolchain at `admitRoot` (by default the compile's), decides with
`plant`, and checks the rule; then decides again through the world's corpus, the files it covers removed, with the
same admission, and checks that the verdict is the one the files on disk gave. -/
def expectRule (failures : IO.Ref (Array String)) (what rule : String) (setup : FilePath → IO World)
    (plant : Trace → Trace := id) (admitRoot : World → FilePath := (·.spec.toolchainRoot)) : IO Unit := do
  IO.FS.withTempDir fun dir => do
    let w ← setup dir
    let adm := Admission.ofStart (← Lean.Toolchain.admitPinned (admitRoot w) (dir / "verified") IO.Process.output)
    let (v, d) ← decide adm w.spec w.store (plant := plant)
    let reason := match v with | .keep _ => "" | .compile r => s!" ({r.render})"
    check failures (ruleOf v == rule && d.rule.map (·.label) == (if rule == "keep" then none else some rule))
      s!"{what}: {rule}, got {ruleOf v}{reason}"
    let (files, covered) ← w.corpus
    for f in covered do
      if ← f.pathExists then IO.FS.removeFile f
    let (v', _) ← decide adm w.spec (← Store.ofDir w.store.root w.store.workspace) (files := files) (plant := plant)
    check failures (sameVerdict v v') s!"{what}: through a corpus, {ruleOf v}, got {ruleOf v'}"

def main : IO UInt32 := do
  let failures ← IO.mkRef #[]
  expectRule failures "no entry" "no-entry" fun dir => mkWorld dir
  expectRule failures "an entry whose trace asks nothing" "keep" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace
    return w
  -- the decision takes the toolchain's admission, and refuses without it: an entry that keeps (above) compiles when the
  -- toolchain's manifest changed after it was verified, and when the admission is of another toolchain than the
  -- compile's
  expectRule failures "a toolchain that is not admitted" "toolchain-unverified" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace
    IO.FS.writeFile (w.spec.toolchainRoot / Lean.Toolchain.manifestFile) "edited after its verification\n"
    return w
  expectRule failures "an admission of another toolchain" "toolchain-unverified" (admitRoot := (·.dir / "toolchain"))
    fun dir => do
      let w ← mkWorld dir
      admittedToolchain (dir / "other")
      let w := {w with spec := {w.spec with toolchainRoot := dir / "other"}}
      discard <| w.addEntry w.trace
      return w
  expectRule failures "the cutoff disabled" "cutoff-disabled" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace
    w.store.setControl {enabled := false, generation := 1, reason := some "audit"}
    return w
  expectRule failures "an unreadable control" "store-unreadable" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace
    IO.FS.createDirAll (w.store.ctlPath.parent.get!)
    IO.FS.writeFile w.store.ctlPath "{"
    return w
  expectRule failures "a precompiled module" "ineligible" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace
    return {w with spec := {w.spec with precompile := true}}
  expectRule failures "an import's .olean that its record does not bind" "binding" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace
    IO.FS.writeBinFile (dir / "A.olean") "A olean, rebuilt".toUTF8
    return w
  expectRule failures "an import's record that is not the one its producer recorded" "binding" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace
    return {w with spec := {w.spec with contribDigests := w.spec.contribDigests.insert `A (sha256Bytes "x".toUTF8)}}
  expectRule failures "an import with no producer digest" "binding" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace
    return {w with spec := {w.spec with contribDigests := {}}}
  expectRule failures "an import whose importArts names no record" "binding" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace
    let arts : NameMap ImportArtifacts := ({} : NameMap ImportArtifacts).insert `A
      {toArrays := #[#[dir / "A.olean"]], origin? := some .workspace}
    return {w with spec := {w.spec with setup := {w.spec.setup with importArts := arts}}}
  expectRule failures "an import whose compile read past the seal" "sealed-closure" fun dir => do
    let w ← mkWorld dir (fun c => {c with sealedRead := true})
    discard <| w.addEntry w.trace
    return w
  expectRule failures "an import whose record is incomplete" "incomplete-closure" fun dir => do
    let w ← mkWorld dir (fun c => {c with complete := false})
    discard <| w.addEntry w.trace
    return w
  expectRule failures "an import whose read-back record is incomplete (PC6)" "incomplete-closure" fun dir => do
    let w ← mkWorld dir (fun c => {c with provenance := .reconstructed, complete := false})
    discard <| w.addEntry w.trace
    return w
  expectRule failures "`import all` of a sealed internal" "seal-breach" fun dir => do
    let w ← mkWorld dir (fun c => {c with sealedInternals := true}) (imports := #[{module := `A, importAll := true}])
    discard <| w.addEntry w.trace
    return w
  expectRule failures "a sealed internal imported without `all`" "keep" fun dir => do
    let w ← mkWorld dir (fun c => {c with sealedInternals := true})
    discard <| w.addEntry w.trace
    return w
  expectRule failures "a truncated trace in the store" "store-unreadable" fun dir => do
    let w ← mkWorld dir
    let name ← w.addEntry w.trace
    let some e := (← w.store.readEntry name).toOption | throw <| IO.userError "entry"
    let bytes ← IO.FS.readBinFile (w.store.casPath e.trace)
    IO.FS.writeBinFile (w.store.casPath e.trace) (bytes.extract 0 (bytes.size - 3))
    return w
  expectRule failures "a trace of version 3" "version" fun dir => do
    let w ← mkWorld dir
    let bytes := w.trace.encode
    discard <| w.addEntry w.trace (traceBytes? := some (bytes.set! 4 3))
    return w
  -- An entry of another version than `entryVersion` (2): version 1, which a Lake before the build commit (PC14 r11)
  -- wrote, is of an older namespace and refused
  expectRule failures "an entry of version 1" "version" fun dir => do
    let w ← mkWorld dir
    let name ← w.addEntry w.trace
    let some e := (← w.store.readEntry name).toOption | throw <| IO.userError "entry"
    let v2 := (canonicalJson e.toJson).replace "\"v\":2" "\"v\":1"
    let name2 ← w.store.putBytes v2.toUTF8
    IO.FS.writeFile (w.store.idxPath (compileIdentity w.spec)) (canonicalJson (toJson #[name2]))
    return w
  expectRule failures "a trace that names another compile" "binding" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry {w.trace with identity := bytesOfHex (sha256Bytes "other".toUTF8).hex}
    return w
  expectRule failures "a trace of another runtime" "binding" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry {w.trace with runtimeDigest := some (bytesOfHex (sha256Bytes "other".toUTF8).hex)}
    return w
  -- PC17: the stored trace must vouch that its compile loaded nothing through the search path; the current setup's
  -- `importArtsComplete` never stands in for it
  expectRule failures "a trace without searchFree, the setup's flag on" "binding" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry {w.trace with searchFree := false}
    return {w with spec := {w.spec with setup := {w.spec.setup with importArtsComplete := true}}}
  expectRule failures "a trace with search loads" "binding" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry {w.trace with searchFree := false, searchLoads := #[`Init.Prelude]}
    return w
  -- a trace written before searchFree was (version 1) is refused by its version
  expectRule failures "a version 1 trace" "version" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace (traceBytes? := some (w.trace.encode.set! 4 1))
    return w
  expectRule failures "a runtime that could not be measured" "uncacheable:runtime" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace
    return {w with spec := {w.spec with runtimeDigest := none}}
  expectRule failures "a trace that ran out of heartbeats" "uncacheable:heartbeats" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry {w.trace with flags := #[(.heartbeats, "command 3")]}
    return w
  expectRule failures "the newest entry cannot be kept and an older one can" "keep" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace (stamp := 1)
    discard <| w.addEntry {w.trace with flags := #[(.heartbeats, "command 3")]} (stamp := 2)
    return w
  expectRule failures "a trace whose imports were loaded at the server level" "uncacheable:serverImports" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry {w.trace with flags := #[(.serverImports, "Elab.inServer")]}
    return w
  expectRule failures "a question whose answer changed" "question" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry (w.asking #[({kind := .tables, selector := .loaded}, ⟨1, 1⟩)])
    return w
  -- a plant (`lake usage replay --plant KIND`) drops its kind's questions from each candidate: the changed answer of
  -- that kind no longer counts, and a plant of another kind leaves it counting
  expectRule failures "a question whose answer changed, its kind planted" "keep"
      (plant := fun t => {t with questions := t.questions.filter (·.1.kind != .tables)}) fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry (w.asking #[({kind := .tables, selector := .loaded}, ⟨1, 1⟩)])
    return w
  expectRule failures "a question whose answer changed, another kind planted" "question"
      (plant := fun t => {t with questions := t.questions.filter (·.1.kind != .resolve)}) fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry (w.asking #[({kind := .tables, selector := .loaded}, ⟨1, 1⟩)])
    return w
  expectRule failures "a question whose answer holds" "keep" fun dir => do
    let w ← mkWorld dir
    let q : Question := {kind := .tables, selector := .loaded}
    discard <| w.addEntry (w.asking #[(q, ← w.answer q)])
    return w
  -- the githash pair (task 1.5): a compile that read the githash compiles when only COMPILE.json's githash changes,
  -- with the same compiler digest and identity; its twin that read no githash keeps
  expectRule failures "a githash reader, same githash" "keep" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry (w.asking #[({kind := .toolchainInfo}, ← w.answer {kind := .toolchainInfo})])
    return w
  expectRule failures "a githash reader, another githash" "question" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry (w.asking #[({kind := .toolchainInfo}, ← w.answer {kind := .toolchainInfo})])
    return {w with spec := {w.spec with toolchainGithash := "h"}}
  expectRule failures "its twin that read no githash, another githash" "keep" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace
    return {w with spec := {w.spec with toolchainGithash := "h"}}
  -- file checks (`ReadCheck`): re-observed before a keep, rooted at the workspace (`ws:`) and the toolchain (`tc:`)
  expectRule failures "an entry whose workspace file check holds" "keep" fun dir => do
    let w ← mkWorld dir
    let c ← checkedFile dir "ws" "data/in.txt" "input"
    discard <| w.addEntry w.trace (reads := some (← w.putChecks #[c]))
    return w
  expectRule failures "an entry whose workspace file changed" "io" fun dir => do
    let w ← mkWorld dir
    let c ← checkedFile dir "ws" "data/in.txt" "input"
    discard <| w.addEntry w.trace (reads := some (← w.putChecks #[c]))
    IO.FS.writeFile (dir / "data/in.txt") "inpuT"
    return w
  expectRule failures "an entry whose workspace file is gone" "io" fun dir => do
    let w ← mkWorld dir
    let c ← checkedFile dir "ws" "data/in.txt" "input"
    discard <| w.addEntry w.trace (reads := some (← w.putChecks #[c]))
    IO.FS.removeFile (dir / "data/in.txt")
    return w
  expectRule failures "an entry whose looked-up file now exists" "io" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace (reads := some (← w.putChecks #[{path := "ws:opt.txt", op := "stat", expect := "absent"}]))
    IO.FS.writeFile (dir / "opt.txt") ""
    return w
  expectRule failures "an entry whose toolchain file check holds" "keep" fun dir => do
    let w ← mkWorld dir
    let c ← checkedFile (dir / "toolchain") "tc" "lib/lean/Lake/Version.olean" "lake version"
    discard <| w.addEntry w.trace (reads := some (← w.putChecks #[c]))
    return w
  expectRule failures "an entry whose toolchain file changed" "io" fun dir => do
    let w ← mkWorld dir
    let c ← checkedFile (dir / "toolchain") "tc" "lib/lean/Lake/Version.olean" "lake version"
    discard <| w.addEntry w.trace (reads := some (← w.putChecks #[c]))
    IO.FS.writeFile (dir / "toolchain/lib/lean/Lake/Version.olean") "lake version 2"
    return w
  expectRule failures "the newest entry's file changed and an older one's checks hold" "keep" fun dir => do
    let w ← mkWorld dir
    let old ← checkedFile dir "ws" "a.txt" "a"
    discard <| w.addEntry w.trace (stamp := 1) (reads := some (← w.putChecks #[old]))
    let new ← checkedFile dir "ws" "b.txt" "b"
    discard <| w.addEntry w.trace (stamp := 2) (reads := some (← w.putChecks #[new]))
    IO.FS.writeFile (dir / "b.txt") "B"
    return w
  expectRule failures "an entry whose read checks are missing from the store" "store-unreadable" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace (reads := some (sha256Bytes "never stored".toUTF8))
    return w
  expectRule failures "an entry whose read checks are of another version" "store-unreadable" fun dir => do
    let w ← mkWorld dir
    discard <| w.addEntry w.trace (reads := some (← w.store.putBytes "{\"checks\":[],\"v\":2}".toUTF8))
    return w
  -- the index keeps the newest `indexSize` entries, newest first
  IO.FS.withTempDir fun dir => do
    let w ← mkWorld dir
    let mut names := #[]
    for i in [0:indexSize + 1] do
      names := names.push (← w.addEntry w.trace (stamp := i))
    match ← w.store.lookup (compileIdentity w.spec) with
    | .ok found =>
      check failures (found == (names.reverse.extract 0 indexSize))
        s!"the index holds the {indexSize} newest entries, newest first"
    | .error e => check failures false s!"the index reads: {e}"
    -- a blob whose bytes are not its name's SHA-256 does not read
    let h ← w.store.putBytes "blob".toUTF8
    IO.FS.writeBinFile (w.store.casPath h) "bolb".toUTF8
    check failures ((← w.store.readBlob h) matches .error _) "a blob with other bytes does not read"
  -- The delta (C5 step 6): an entry records the closure its self-check answered (`ClosureRecord`); against a closure
  -- that differs only in `A`'s record, a question none of whose keys the edit changed is unchanged, and the rest is
  -- answered; the delta does not apply without the old record, or under another answering identity or shape
  let x : Question := {kind := .const, names := #[`X], selector := .privateConst, field := .semantic}
  let z : Question := {x with names := #[`Z]}
  IO.FS.withTempDir fun dir => do
    let w0 ← mkWorld dir (fun c => {c with consts := #[row `X 1]})
    let (c0, o0) ← w0.closure
    let some rec ← closureRecord? w0.store c0 w0.spec.toolchainGithash o0
      | check failures false "delta: UNKNOWN: this process has no answering identity"
    -- the old record is in the store, as an entry's `contrib` puts it
    discard <| w0.store.putBytes (← IO.FS.readBinFile (dir / "A.qcontrib"))
    let w1 ← mkWorld dir (fun c => {c with consts := #[row `X 1, row `Z 2]})
    let (c1, o1) ← w1.closure
    match ← planDelta w1.store rec c1 w1.spec.toolchainGithash o1 with
    | none => check failures false "delta: it applies when only a record changed"
    | some p =>
      check failures (p.changed.size == 1) "delta: one module changed"
      check failures (!p.affects x) "delta: a question of a key the edit left alone is unchanged"
      check failures (p.affects z) "delta: a question of a key the edit added is answered"
      check failures (p.affects {kind := .closureLoads}) "delta: closureLoads is answered once a record changed"
      check failures (!p.affects {kind := .modules, selector := .closure}) "delta: a kind of the closure's entries is unchanged"
    check failures ((← planDelta w1.store {rec with answerer := "another"} c1 w1.spec.toolchainGithash o1).isNone)
      "delta: none under another answering identity"
    check failures ((← planDelta w1.store rec c1 "another githash" o1).isNone) "delta: none under another githash"
    match rec.records[0]? with
    | some (_, old) =>
      IO.FS.removeFile (w1.store.casPath old)
      check failures ((← planDelta w1.store rec c1 w1.spec.toolchainGithash o1).isNone)
        "delta: none when the store lacks the old record"
    | none => check failures false "delta: UNKNOWN: the closure record lists no module"
  -- LAKE_USAGE_DELTA_CHECK and its control: an unchanged question whose full answer holds passes and the entry keeps;
  -- an entry whose closure record vouches for an answer that the closure never gave (which the self-check never
  -- writes) fails the decision, naming the question
  IO.FS.withTempDir fun dir => do
    let w0 ← mkWorld dir (fun c => {c with consts := #[row `X 1]})
    let (c0, o0) ← w0.closure
    let some rec ← closureRecord? w0.store c0 w0.spec.toolchainGithash o0
      | check failures false "delta check: UNKNOWN: this process has no answering identity"
    discard <| w0.store.putBytes (← IO.FS.readBinFile (dir / "A.qcontrib"))
    discard <| w0.addEntry (w0.asking #[(x, ← w0.answer x)]) (closure? := some rec)
    let w1 ← mkWorld dir (fun c => {c with consts := #[row `X 1, row `Z 2]})
    let adm := Admission.ofStart (← Lean.Toolchain.admitPinned w1.spec.toolchainRoot (dir / "verified")
      IO.Process.output)
    match ← (decide adm w1.spec w1.store (deltaCheck? := some true)).toBaseIO with
    | .ok (v, _) => check failures (ruleOf v == "keep") s!"delta check: an unchanged question that holds passes, keep, got {ruleOf v}"
    | .error e => check failures false s!"delta check: an unchanged question that holds passes, got: {e}"
    discard <| w1.addEntry (w1.asking #[(x, dig 99)]) (stamp := 1) (closure? := some rec)
    match ← (decide adm w1.spec w1.store (deltaCheck? := some true)).toBaseIO with
    | .ok (v, _) => check failures false s!"delta check: a vouched answer the closure never gave fails, got {ruleOf v}"
    | .error e => check failures ((toString e).contains "LAKE_USAGE_DELTA_CHECK")
      s!"delta check: a vouched answer the closure never gave fails the decision ({e})"
    match ← (decide adm w1.spec w1.store).toBaseIO with
    | .ok (v, _) => check failures (ruleOf v == "keep") s!"delta check: off, the same decision keeps the older entry, got {ruleOf v}"
    | .error e => check failures false s!"delta check: off, the decision does not fail, got: {e}"
  let fs ← failures.get
  if fs.isEmpty then
    IO.println "usageAnswer decide: all checks passed"
    return 0
  IO.println s!"usageAnswer decide: {fs.size} checks failed"
  return 1
