import Lean
/-!
LINUX-2693: compile real non-module-system imports with `--usage`, compare each imported-read
record with its provider's own record, check public callbacks that read imported state without
getters, round-trip scalar/deferred digests, and preserve serializable references with an unvouched fallback.
All generated files live in a private temporary directory.

The v15 JSON contract used here has flat rows, with the digest last:
`found`: module/name/digest; `readDecls`: extension/module/name/digest;
`readModules`: extension/module/digest; `readScopes`: extension/namespace/digest;
`readStates`: extension/digest; `readInstances`: class/digest.
`readHeaders`: module/header digest, independently of ordinary all-constant observations.
Own rows are `extDecls`: extension/name/digest; `extMods`: extension/digest;
`extScopes`: extension/namespace/digest; `extInsts`: class/digest.
`ownTheorems` holds exact, non-Merkle theorem kernel digests, including proof annotations.
Theorem `found` rows combine semantic `own` and exact data; names in `used` keep the semantic rule.
`foundAll` is null when unused, otherwise the digest of import-order module/observation pairs.
Each module observation combines moduleDigest with ownTheorems when that table is nonempty.
The other closure-valued records use the same pair encoding, restricted to modules with entries.
-/

open Lean ModuleUsage

namespace ModuleUsageReads

def require (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw <| IO.userError message

def name (n : Name) : Json := .arr <| n.components.toArray.map fun c =>
  match c with
  | .str _ s => .str s
  | .num _ i => toJson i
  | .anonymous => .arr #[]

def field (j : Json) (key : String) : IO Json := IO.ofExcept <| j.getObjVal? key

def rows (j : Json) (key : String) (arity : Nat) : IO (Array (Array Json)) := do
  let xs ← IO.ofExcept <| (← field j key).getArr?
  let keys ← xs.mapM fun x => return (← IO.ofExcept x.getArr?).pop
  require (keys.toList.eraseDups.length == keys.size) s!"{key}: duplicate record keys"
  xs.mapM fun x => do
    let row ← IO.ofExcept x.getArr?
    require (row.size == arity) s!"{key}: expected {arity} columns, got {x.compress}"
    let d ← IO.ofExcept row.back!.getStr?
    require (Digest.ofHex? d).isSome s!"{key}: invalid digest {d}"
    return row

def lookup (xs : Array (Array Json)) (key : Array Json) : IO Json := do
  let selected := xs.filter fun row => row.pop == key
  require (selected.size == 1) s!"expected exactly one row for {Json.arr key}, got {Json.arr (selected.map Json.arr)}"
  return selected[0]!.back!

def absent (xs : Array (Array Json)) (key : Array Json) : IO Unit :=
  require (!(xs.any fun row => row.pop == key)) s!"unexpected read of {Json.arr key}"

/-- No read of `key` in `xs` beyond the one `base` holds: the fixture's own extensions are workspace registrations,
whose import records a read of their imported entries (the strict policy, `ToolchainMark`), so a compile that only
imports `A` (`base`) has that row already; an operation adds no read when its row is the import's. -/
def absentBeyond (base xs : Array (Array Json)) (key : Array Json) : IO Unit :=
  require (!(xs.any fun row => row.pop == key && !base.contains row)) s!"unexpected read of {Json.arr key}"

def pairDigest (pairs : Array (Name × Json)) : IO Json := do
  let pairs ← pairs.mapM fun (n, j) => do
    let s ← IO.ofExcept j.getStr?
    let some d := Digest.ofHex? s | throw <| IO.userError s!"invalid digest {s}"
    return (n, d)
  return toJson <| (({} : Enc).array pairs fun e (n, d) => e.name n |>.digest d).finish.hex

def checkEqual (actual expected : Json) (label : String) : IO Unit :=
  require (actual == expected) s!"{label}: expected {expected.compress}, got {actual.compress}"

def decodeName (j : Json) : IO Name := do
  (← IO.ofExcept j.getArr?).foldlM (init := Name.anonymous) fun n c => do
    match c with
    | .str s => return n.str s
    | _ => return n.num (← IO.ofExcept (fromJson? c))

def decodeDigest (j : Json) : IO Digest := do
  let s ← IO.ofExcept j.getStr?
  let some d := Digest.ofHex? s | throw <| IO.userError s!"invalid digest {s}"
  return d

def theoremObservation (semantic exact : Json) : IO Json := do
  return toJson <| (({} : Enc).digest (← decodeDigest semantic) |>.digest (← decodeDigest exact)).finish.hex

/-- `Lean.ModuleUsage.exactReadDigest`: the row of a by-name read whose semantic digest a `used` digest covers. -/
def exactObservation (exact : Json) : IO Json := do
  return toJson <| (({} : Enc).str "exact" |>.digest (← decodeDigest exact)).finish.hex

def moduleObservation (j : Json) : IO Json := do
  let semantic ← field j "moduleDigest"
  let exact ← rows j "ownTheorems" 2
  if exact.isEmpty then return semantic
  let mut e := ({} : Enc).digest (← decodeDigest semantic) |>.nat exact.size
  for row in exact do e := e.name (← decodeName row[0]!) |>.digest (← decodeDigest row[1]!)
  return toJson e.finish.hex

/-- The `private%` elaborator and the `Lean.ModuleUsage.objDigest` shim, for the source of a test module. -/
def objDigestShim : String :=
  r##"-- The private declaration `n` of module `m`: `objDigest` is private to the usage writer.
open Lean Elab Term in
elab "private% " m:ident n:ident : term => return mkConst (mkPrivateNameCore m.getId n.getId)
/-- `ModuleUsage.objDigest`, which `Lean.Util.ModuleUsage.Basic` keeps private. -/
@[never_extract] def Lean.ModuleUsage.objDigest {α : Type} (value : α) : Option Lean.ModuleUsage.Digest :=
  (private% Lean.Util.ModuleUsage.Basic Lean.ModuleUsage.objDigest) value
"##

def attrs : String := "import Lean\nopen Lean\n" ++ objDigestShim ++
  r##"initialize declExt : MapDeclarationExtension Nat ← mkMapDeclarationExtension `declExt
initialize stateExt : SimplePersistentEnvExtension Nat (Array Nat) ←
  registerSimplePersistentEnvExtension {
    name := `stateExt
    addEntryFn := fun s n => s.push n
    addImportedFn := fun ess => ess.foldl (· ++ ·) #[]
  }
initialize delayedExt : SimplePersistentEnvExtension (Thunk Nat) (Array (Thunk Nat)) ←
  registerSimplePersistentEnvExtension {
    name := `delayedExt
    addEntryFn := fun s value => s.push value
    addImportedFn := fun ess => ess.foldl (· ++ ·) #[]
  }
initialize scopeExt : SimpleScopedEnvExtension Nat (Array Nat) ←
  registerSimpleScopedEnvExtension {
    name := `scopeExt
    initial := #[]
    addEntry := fun s n => s.push n
  }
initialize refScopeExt : SimpleScopedEnvExtension (Option (IO.Ref Nat)) (Array (Option (IO.Ref Nat))) ←
  registerSimpleScopedEnvExtension {
    name := `refScopeExt
    initial := #[]
    addEntry := fun s value => s.push value
  }
initialize callbackExt : PersistentEnvExtension Nat Nat Nat ← registerPersistentEnvExtension {
  name := `callbackExt
  mkInitial := pure 0
  addImportedFn := fun ess => pure <| ess.foldl (fun n xs => xs.foldl (· + ·) n) 0
  addEntryFn := (· + ·)
  exportEntriesFn := fun n => if n == 0 then #[] else #[n]
}
-- The callback tests' extensions: their states hold the sum of the imported entries, but their exporters return the
-- local entries alone and record nothing, so only the callback that receives the state can record its read.
initialize sumExt : SimplePersistentEnvExtension Nat Nat ← registerSimplePersistentEnvExtension {
  name := `sumExt
  addEntryFn := (· + ·)
  addImportedFn := fun ess => ess.foldl (fun n xs => xs.foldl (· + ·) n) 0
}
initialize sumScopeExt : SimpleScopedEnvExtension Nat Nat ← registerSimpleScopedEnvExtension {
  name := `sumScopeExt
  initial := 0
  addEntry := (· + ·)
}
-- Simple extensions that decline the simple helpers' purity at import (`ImportReadPolicy.pureImport := some false`):
-- the import records a read of their imported entries, as it does for a generic callback.
initialize recordedSimpleExt : SimplePersistentEnvExtension Nat Nat ←
  registerSimplePersistentEnvExtensionWithPolicy (usagePolicy := { pureImport := some false }) {
    name := `recordedSimpleExt
    addEntryFn := (· + ·)
    addImportedFn := fun ess => ess.foldl (fun n xs => xs.foldl (· + ·) n) 0
  }
initialize recordedScopeExt : SimpleScopedEnvExtension Nat Nat ←
  registerSimpleScopedEnvExtensionWithPolicy (usagePolicy := { «scoped» := true, pureImport := some false }) {
    name := `recordedScopeExt
    initial := 0
    addEntry := (· + ·)
  }
structure Scalars where
  text : String
  byte : UInt8
  short : UInt16
  word : UInt32
  wide : UInt64
  flag : Bool
  tail : UInt8
  deriving Inhabited
structure Payload where
  string : String
  name : Name
  nat : Nat
  array : Array (Nat × String)
  bytes : ByteArray
  scalars : Scalars
  expr : Expr
  thunk : Thunk (Nat × String)
  task : Task (Nat × String)
  ref : IO.Ref (Nat × String)
initialize payloadExt : SimplePersistentEnvExtension Payload (Array Payload) ←
  registerSimplePersistentEnvExtension {
    name := `payloadExt
    addEntryFn := fun s p => s.push p
    addImportedFn := fun ess => ess.foldl (· ++ ·) #[]
  }
def makePayload : IO Payload := do
  let ref ← IO.mkRef (23, "ref")
  let token ← ref.get
  return {
    string := "héllo\u0000world"
    name := .num (.str (.str .anonymous "a.b") "λ»") 18446744073709551629
    nat := 340282366920938463463374607431768211507
    array := #[(0, ""), (18446744073709551629, "array"), (7, "λ")]
    bytes := ⟨#[0, 1, 127, 128, 255]⟩
    scalars := ⟨"scalar fields", 251, 65521, 4294967291, 18446744073709551557, true, 199⟩
    expr := mkLambda `x .implicit (mkConst ``Nat)
      (mkApp (mkConst ``Nat.succ) (.bvar 0))
    thunk := ⟨fun _ => (token.1, "thunk")⟩
    task := Task.spawn fun _ => (token.1, "task")
    ref
  }
def plainPayload (p : Payload) :=
  (p.string, p.name, p.nat, p.array, p.bytes, p.scalars, p.expr, p.thunk, p.task)
def payloadDigestJson {α : Type} (value : α) : Json :=
  toJson ((ModuleUsage.objDigest value).map (·.hex))
def payloadDigests (p : Payload) : Json := Json.mkObj [
  ("string", payloadDigestJson p.string),
  ("name", payloadDigestJson p.name),
  ("nat", payloadDigestJson p.nat),
  ("array", payloadDigestJson p.array),
  ("bytes", payloadDigestJson p.bytes),
  ("scalars", payloadDigestJson p.scalars),
  ("expr", payloadDigestJson p.expr),
  ("thunk", payloadDigestJson p.thunk),
  ("task", payloadDigestJson p.task),
  ("ref", payloadDigestJson p.ref),
  ("nested", payloadDigestJson (plainPayload p)),
  ("withRef", payloadDigestJson p)]
def checkChanges (p : Payload) : IO Bool := do
  let d {α : Type} (value : α) := ModuleUsage.objDigest value
  let token ← p.ref.get
  let changedThunk := Thunk.mk fun _ => (token.1 + 1, "thunk")
  let changedTask := Task.spawn fun _ => (token.1 + 1, "task")
  let changedRef ← IO.mkRef (token.1 + 1, "ref")
  return d p.string != d (p.string ++ "!") &&
    d p.name != d (Name.str p.name "child") &&
    d p.nat != d (p.nat + 1) &&
    d p.array != d p.array.reverse &&
    d p.bytes != d (p.bytes.push 0) &&
    d p.scalars != d { p.scalars with text := "other scalar fields" } &&
    d p.scalars != d { p.scalars with byte := 250 } &&
    d p.scalars != d { p.scalars with short := 65520 } &&
    d p.scalars != d { p.scalars with word := 4294967290 } &&
    d p.scalars != d { p.scalars with wide := 18446744073709551556 } &&
    d p.scalars != d { p.scalars with flag := false } &&
    d p.scalars != d { p.scalars with tail := 198 } &&
    d p.expr != d (mkLambda `y .default (mkConst ``Nat) (.bvar 0)) &&
    d p.thunk != d changedThunk &&
      d (plainPayload p) != d (plainPayload { p with thunk := changedThunk }) &&
    d p.task != d changedTask &&
      d (plainPayload p) != d (plainPayload { p with task := changedTask }) &&
    d p.ref == none && d changedRef == none && d p == none &&
    d { p with ref := changedRef } == none &&
    d (Thunk.mk fun _ => p.ref) == none && d (Task.spawn fun _ => p.ref) == none
"##

def provider : String := r##"import Attr
open Lean
/-! Provider module documentation. -/
/-- the provider's documented value -/
def f : Nat := nat_lit 37
def g : Nat := nat_lit 9
structure Shape where
  field : Nat
class FixtureClass where
  token : Nat
instance fixtureInst : FixtureClass := ⟨73⟩
class OtherClass where
  other : Nat
instance otherInst : OtherClass := ⟨91⟩
def matcher (n : Nat) : Nat := match n with
  | 0 => 3
  | 1 => 5
  | _ => 7
namespace FixtureScope
end FixtureScope
run_cmd do
  modifyEnv fun env => declExt.insert env `f 19
  modifyEnv fun env => stateExt.addEntry env 11
  modifyEnv fun env => scopeExt.addScopedEntry env `FixtureScope 17
  let reference ← IO.mkRef 0
  modifyEnv fun env => refScopeExt.addScopedEntry env `ReferenceScope (some reference)
  modifyEnv fun env => refScopeExt.addScopedEntry env `PlainScope none
  modifyEnv fun env => callbackExt.addEntry env 13
  modifyEnv fun env => sumExt.addEntry env 13
  modifyEnv fun env => sumScopeExt.addEntry env 13
  let p ← makePayload
  let independent ← makePayload
  unless payloadDigests p == payloadDigests independent do
    throwError "independently allocated equal payloads have different digests"
  unless ← checkChanges p do throwError "object digest ignores a changed field"
  IO.FS.writeFile "A.objects.json" (payloadDigests p).compress
  modifyEnv fun env => payloadExt.addEntry env p
"##

/-- A workspace's `MapDeclarationExtension` of payloads: `mkMapDeclarationExtension` builds every function its relaxed
flags vouch for (`ToolchainMark`), so a workspace's registration keeps them (LINUX-2693). -/
def attrMap : String := r##"import Attr
open Lean
initialize payloadMapExt : MapDeclarationExtension Payload ← mkMapDeclarationExtension `payloadMapExt
"##

/-- A provider of one reference-bearing entry of `payloadMapExt`, and nothing of `Attr`'s own extensions. -/
def mapProvider : String := r##"import AttrMap
open Lean
def f2 : Nat := nat_lit 2
run_cmd do
  let p ← makePayload
  modifyEnv fun env => payloadMapExt.insert env `f2 p
"##

def compile (dir : System.FilePath) (moduleName source : String) : IO Json := do
  IO.FS.writeFile (dir / s!"{moduleName}.lean") source
  let inherited := (← IO.getEnv "LEAN_PATH").getD ""
  let path := System.SearchPath.toString ([dir] ++ System.SearchPath.parse inherited)
  let out ← IO.Process.output {
    cmd := "lean"
    args := #[s!"--root={dir}", "-o", s!"{moduleName}.olean", s!"--usage={moduleName}.usage", s!"{moduleName}.lean"]
    cwd := dir
    env := #[("LEAN_PATH", some path)]
  }
  require (out.exitCode == 0) s!"lean {moduleName} failed ({out.exitCode}):\n{out.stdout}\n{out.stderr}"
  IO.ofExcept <| Json.parse (← IO.FS.readFile (dir / s!"{moduleName}.usage"))

def importer (body : String) : String := "import A\nopen Lean\n" ++ body

def noCoarse (j : Json) : IO Unit := do
  checkEqual (← field j "foundAll") .null "unexpected all-declaration read"
  checkEqual (← field j "readHeaders") (.arr #[]) "unexpected imported-header read"
  let states ← rows j "readStates" 2
  absent states #[name `Lean.Meta.instanceExtension]
  absent states #[name `Lean.classExtension]
  absent states #[name `Lean.Meta.Match.Extension.extension]
  let modules ← rows j "readModules" 3
  for ext in [`Lean.Meta.instanceExtension, `Lean.classExtension, `Lean.Meta.Match.Extension.extension] do
    absent modules #[name ext, name `A]

#eval show IO Unit from IO.FS.withTempDir fun dir => do
  let _ ← compile dir "Attr" attrs
  let a ← compile dir "A" provider
  let own ← rows a "own" 2
  let decls ← rows a "extDecls" 3
  let mods ← rows a "extMods" 2
  let scopes ← rows a "extScopes" 3
  let insts ← rows a "extInsts" 2
  let docExt := name `Lean.docStringExt
  let matcherExt := name `Lean.Meta.Match.Extension.extension

  -- Only the real header diagnostic reads an import in an otherwise trivial compile.
  let trivialProvider ← compile dir "Trivial" "import Lean\n"
  let trivial ← compile dir "B" "import Trivial\n"
  checkEqual (← field trivial "foundAll") .null "trivial importer foundAll"
  for key in ["readDecls", "readHeaders", "readScopes", "readInstances"] do
    checkEqual (← field trivial key) (.arr #[]) s!"trivial importer {key}"
  -- Elaborating the end of input reads the command elaborator, macro and deprecated-syntax tables, and the linters
  -- it runs read the linter sets and the missing-docs table; loading the imports reads every module's `[init]` entries,
  -- which pick the initializers that run, and the imported entries of each extension whose import callback is not
  -- declared pure (`ImportReadPolicy.pureImport`, pinned by the census), which sees them all
  -- (`finalizePersistentExtensions`): no other state, so import and `writeUsage` record none.
  let eoiStates := [`Lean.Elab.Command.commandElabAttribute, `Lean.Elab.macroAttribute,
    `Lean.Elab.deprecatedSyntaxExt, `Lean.Linter.linterSetsExt, `Lean.Linter.MissingDocs.missingDocsExt,
    `Lean.regularInitAttr]
  let importStates := (← persistentEnvExtensionsRef.get).filterMap fun e =>
    if e.usagePolicy.pureImport != some true && e.usagePolicy.moduleEntries then some e.name else none
  require (!importStates.isEmpty) "no extension is recorded at import"
  let trivialStates ← rows trivial "readStates" 2
  for row in trivialStates do
    require ((eoiStates ++ importStates.toList).any (name · == row[0]!))
      s!"trivial importer reads state {row[0]!.compress}"
  for n in importStates do
    require (trivialStates.any (·[0]! == name n)) s!"the import does not record the import callback of {n}"
  let deprecatedDigest ← lookup (← rows trivialProvider "extMods" 2) #[name `Lean.deprecatedModuleExt]
  checkEqual (← field trivial "readModules")
    (.arr #[.arr #[name `Lean.deprecatedModuleExt, name `Trivial, deprecatedDigest]])
    "only the imported-module deprecation check reads trivial imported data"

  -- K1: two cache hits by computed name have one kernel-data record, not a term use.
  let found ← compile dir "B" <| importer r##"run_cmd do
  let env ← getEnv
  let n := Name.str .anonymous (String.singleton 'f')
  for _ in [0:2] do
    let some ci := env.find? n | throwError "missing computed f"
    unless ci.value? == some (mkRawNatLit 37) do throwError "wrong f value"
"##
  let fs ← rows found "found" 3
  checkEqual (← lookup fs #[name `A, name `f]) (← lookup own #[name `f]) "K1 provider digest"
  let fromA := fs.filter fun row => row[0]! == name `A
  require (fromA.size == 1) s!"K1 read unrelated A declarations: {Json.arr (fromA.map Json.arr)}"
  let used ← IO.ofExcept <| (← field found "used").getArr?
  require (!(used.any fun group =>
    match group.getArr? with
    | .ok group => group[0]? == some (name `A)
    | .error _ => false)) "computed lookup was accidentally tested as a term use"
  noCoarse found

  -- K3: the closure digest is over import-order (module,moduleDigest) pairs, not provides.
  let folded ← compile dir "B" <| importer r##"run_cmd do
  let sum := (← getEnv).constants.fold (init := 0) fun sum n ci =>
    if n == `f || n == `g then
      match ci.value? with
      | some (.lit (.natVal k)) => sum + k
      | _ => sum
    else sum
  unless sum == 46 do throwError "fold observed the wrong values"
"##
  let attr ← IO.ofExcept <| Json.parse (← IO.FS.readFile (dir / "Attr.usage"))
  checkEqual (← field folded "foundAll")
    (← pairDigest #[(`Attr, ← moduleObservation attr), (`A, ← moduleObservation a)]) "K3 closure digest"
  checkEqual (← field folded "readHeaders") (.arr #[]) "ordinary folds do not observe headers"

  let headers ← compile dir "B" <| importer r##"run_cmd do
  let env ← getEnv
  let some i := env.getModuleIdx? `A | throwError "missing A module"
  let data := env.header.moduleData[i.toNat]!
  let e := ({} : ModuleUsage.Enc).bool data.isModule |>.array data.imports fun e imp =>
    e.name imp.module |>.bool imp.importAll |>.bool imp.isExported |>.bool imp.isMeta
  let e := data.constNames.foldl (fun (e : ModuleUsage.Enc) n => e.u8 1 |>.name n) e
  let digest := (e.u8 0 |>.array data.extraConstNames fun e n => e.name n).finish
  IO.FS.writeFile "A.header" digest.hex
"##
  checkEqual (← lookup (← rows headers "readHeaders" 2) #[name `A])
    (← field a "headerDigest") "header observation matches provider"
  checkEqual (.str (← IO.FS.readFile (dir / "A.header"))) (← field a "headerDigest")
    "header digest matches deserialized imports and name-array order"

  -- K4: hit and miss are keyed by the extension and defining module, not just the name.
  let byDecl ← compile dir "B" <| importer r##"run_cmd do
  let env ← getEnv
  unless (← findDocString? env `f) == some "the provider's documented value" do
    throwError "wrong imported docstring"
  unless declExt.find? env `f == some 19 do throwError "wrong declaration entry"
  unless (declExt.find? env `g).isNone && (declExt.find? env `matcher).isNone do
    throwError "missing-entry lookup returned a value"
  let some ranges ← findDeclarationRanges? `f | throwError "missing declaration range"
  unless ranges.selectionRange.pos.line == 5 do throwError "wrong declaration range"
  unless (getStructureInfo? env `Shape).any (fun info => info.getProjFn? 0 == some `Shape.field) do
    throwError "wrong imported structure information"
"##
  let rd ← rows byDecl "readDecls" 4
  for ext in [docExt, name `declExt, name `Lean.declRangeExt] do
    checkEqual (← lookup rd #[ext, name `A, name `f])
      (← lookup decls #[ext, name `f]) "K4 provider entry digest"
  let miss ← lookup rd #[name `declExt, name `A, name `g]
  checkEqual miss (← lookup rd #[name `declExt, name `A, name `matcher]) "K4 fixed absent digest"
  require (miss != (← lookup decls #[name `declExt, name `f])) "absent digest equals present entry"
  -- `Shape`'s structure information, an own-table entry, gives it an exact row: its by-name row combines that with its
  -- semantic own (`kernelReadDigest`).
  let structReads ← rows byDecl "found" 3
  checkEqual (← lookup structReads #[name `A, name `Shape])
    (← theoremObservation (← lookup own #[name `Shape]) (← lookup (← rows a "ownTheorems" 2) #[name `Shape]))
    "digested per-declaration K1"
  noCoarse byDecl
  -- `Attr`'s extensions are this workspace's own registrations, each with an import callback of its own, so they get
  -- the strict policy (`ToolchainMark`): B's import records a read of their imported entries,
  -- and A's reference-bearing ones (`payloadExt`, `refScopeExt`, `delayedExt`) have no digest. B is never kept.
  checkEqual (← field byDecl "noskip") (.bool true)
    "a workspace extension's import records its reference-bearing entries, so they disable cutoff"
  -- The same unread reference-bearing entry in a workspace's `MapDeclarationExtension`, whose functions the toolchain
  -- builds: its import reads nothing, so an importer that reads nothing of it keeps its cutoff.
  let _ ← compile dir "AttrMap" attrMap
  let _ ← compile dir "A2" mapProvider
  let unreadMap ← compile dir "B2" "import A2\n#eval (1 : Nat)\n"
  checkEqual (← field unreadMap "noskip") (.bool false)
    "unread reference-bearing entries of a toolchain-built extension do not disable cutoff"

  -- K5: compare the importer's load-time digest with the provider's private-level entries.
  let byModule ← compile dir "B" <| importer r##"run_cmd do
  let env ← getEnv
  let some i := env.getModuleIdx? `A | throwError "missing A module"
  unless stateExt.getModuleEntries env i == #[11] do throwError "wrong module entries"
  let matchers := Meta.Match.Extension.extension.getModuleEntries env i
  unless matchers.any (·.name == `matcher.match_1) do
    throwError "missing imported matcher entry"
  let some docs := getModuleDoc? env `A | throwError "missing module docs"
  unless docs.size == 1 && docs.all (·.doc.contains "Provider module documentation.") do
    throwError "wrong module docs"
"##
  let rm ← rows byModule "readModules" 3
  for ext in [name `stateExt, matcherExt,
      name (mkPrivateNameCore `Lean.DocString.Extension `Lean.moduleDocExt)] do
    checkEqual (← lookup rm #[ext, name `A]) (← lookup mods #[ext]) "K5 loaded extMods"
  absent rm #[docExt, name `A]

  -- K6: state and scope have separate keys and aggregate exactly their provider digests.
  let byState ← compile dir "B" <| importer r##"run_cmd do
  unless stateExt.getState (← getEnv) == #[11] do throwError "wrong whole state"
  modifyEnv fun env => scopeExt.activateScoped env `FixtureScope
  unless scopeExt.getState (← getEnv) == #[17] do throwError "wrong activated scoped state"
"##
  let rs ← rows byState "readStates" 2
  for ext in [name `stateExt, name `scopeExt] do
    checkEqual (← lookup rs #[ext]) (← pairDigest #[(`A, ← lookup mods #[ext])]) "K6 state digest"
  let rsc ← rows byState "readScopes" 3
  checkEqual (← lookup rsc #[name `scopeExt, name `FixtureScope])
    (← pairDigest #[(`A, ← lookup scopes #[name `scopeExt, name `FixtureScope])]) "K6 scope digest"
  absent rs #[docExt]

  -- The full wrapper exposes imports even when the declaration map's sigma drops them.
  let wrapperDigest ← pairDigest #[(`A, ← lookup mods #[name `declExt])]
  let wrappers : List (String × String) := [
    ("getState", r##"run_cmd do
  let ⟨imported, _⟩ := declExt.toEnvExtension.getState (asyncMode := .local) (← getEnv)
  let value : Nat := imported.foldl (fun sum entries =>
    entries.foldl (fun sum entry => sum + entry.2) sum) 0
  unless value == 19 do throwError "wrong wrapper entries"
"##),
    ("modifyState", r##"def result : Nat := 0
run_cmd do
  modifyEnv fun env =>
    declExt.toEnvExtension.modifyState (asyncDecl := `result) env fun ⟨imported, state⟩ =>
      let value : Nat := imported.foldl (fun sum entries =>
        entries.foldl (fun sum entry => sum + entry.2) sum) 0
      ⟨imported, state.insert `result value⟩
  let state := declExt.toPersistentEnvExtension.getState (asyncMode := .local) (← getEnv)
  unless state.find? `result == some 19 do throwError "wrong wrapper callback result"
"##)]
  for (label, body) in wrappers do
    let usage ← compile dir "B" <| importer body
    checkEqual (← lookup (← rows usage "readStates" 2) #[name `declExt])
      wrapperDigest s!"K6 full wrapper {label}"
    absent (← rows usage "readDecls" 4) #[name `declExt, name `A, name `f]

  -- K6 also covers a public callback's input, even when B never calls a state getter. `sumExt` and `sumScopeExt`
  -- export only their local entries and record nothing on output, so each row below comes from the callback alone:
  -- a state writer that hands a caller's callback the current state records it, as `getState` does.
  let callbacks : List (String × Name × String × String) := [
    ("PersistentEnvExtension.modifyState", `sumExt,
      "run_cmd modifyEnv fun env => PersistentEnvExtension.modifyState sumExt env fun (es, s) => ((s + 1) :: es, s)\n",
      "sumExt.getModuleEntries env i == #[14]"),
    ("SimplePersistentEnvExtension.modifyState", `sumExt,
      "run_cmd modifyEnv fun env => sumExt.modifyState env (· + 1)\n",
      "sumExt.getModuleEntries env i == #[]"),
    ("ScopedEnvExtension.modifyState", `sumScopeExt,
      "run_cmd modifyEnv fun env => sumScopeExt.modifyState env (· + 1)\n",
      "(sumScopeExt.ext.getModuleEntries env i).isEmpty"),
    ("EnvExtension.modifyState", `sumExt, r##"run_cmd modifyEnv fun env =>
  sumExt.toEnvExtension.modifyState env fun s => { s with state := ((s.state.2 + 1) :: s.state.1, s.state.2) }
"##, "sumExt.getModuleEntries env i == #[14]"),
    ("exportedEntries", `sumExt, r##"run_cmd do
  unless (sumExt.exportedEntries (← getEnv)).private == #[] do
    throwError "wrong public export callback value"
"##, "sumExt.getModuleEntries env i == #[]")]
  -- Every case runs, so that a failure names each callback whose input went unrecorded.
  let mut unrecorded : Array String := #[]
  for (label, ext, body, exported) in callbacks do
    let usage ← compile dir "B" <| importer body
    try
      checkEqual (← lookup (← rows usage "readStates" 2) #[name ext])
        (← pairDigest #[(`A, ← lookup mods #[name ext])]) s!"K6 {label} callback input"
    catch e => unrecorded := unrecorded.push s!"K6 {label} callback input: {e}"
    let _ ← compile dir "C" s!"import B\nopen Lean\nrun_cmd do
  let env ← getEnv
  let some i := env.getModuleIdx? `B | throwError \"missing B module\"
  unless {exported} do
    throwError \"wrong callback result exported by B\"
"
  require unrecorded.isEmpty ("\n".intercalate unrecorded.toList)
  -- `addEntry` hands the state to the registration's own `addEntryFn` alone, and a simple extension exports its local
  -- entries, not the state: no record.
  -- What a compile that only imports A reads: the import's own records
  let importOnly ← rows (← compile dir "B" <| importer "") "readStates" 2
  let added ← compile dir "B" <| importer "run_cmd modifyEnv fun env => sumExt.addEntry env 1\n"
  absentBeyond importOnly (← rows added "readStates" 2) #[name `sumExt]
  -- Nor do the scope-stack operations and a local entry, which hand no caller the state.
  let scopeOps ← compile dir "B" <| importer
    "section\nnamespace FixtureScope\nend FixtureScope\nend\nrun_cmd modifyEnv (scopeExt.addLocalEntry · 5)\n"
  absentBeyond importOnly (← rows scopeOps "readStates" 2) #[name `scopeExt]

  -- No command reads callbackExt in B. Its automatic exporter still consumes imported sigma.
  let automatic ← compile dir "B" "import A\n"
  checkEqual (← lookup (← rows automatic "readStates" 2) #[name `callbackExt])
    (← pairDigest #[(`A, ← lookup mods #[name `callbackExt])]) "K6 automatic export callback input"
  -- The import records every extension of the fixture: each is a workspace registration with a callback of its own,
  -- so it gets the strict policy (`ToolchainMark`), the simple helpers' pure default included.
  let automaticStates ← rows automatic "readStates" 2
  for ext in [`recordedSimpleExt, `recordedScopeExt, `sumExt, `sumScopeExt] do
    require (automaticStates.any (·[0]! == name ext)) s!"the import does not record {ext}, a workspace registration"
  let _ ← compile dir "C" r##"import B
open Lean
run_cmd do
  let env ← getEnv
  let some b := env.getModuleIdx? `B | throwError "missing B module"
  unless callbackExt.getModuleEntries env b == #[13] do
    throwError "wrong automatic summary owned by B"
"##

  -- The only declExt lookup is inside the thunk, after command elaboration has finished.
  let deferred ← compile dir "B" <| importer r##"run_cmd do
  let captured ← getEnv
  let value := Thunk.mk fun _ =>
    let n := Name.str .anonymous (String.singleton 'f')
    (declExt.find? captured n).getD 0
  modifyEnv fun env => delayedExt.addEntry env value
"##
  checkEqual (← lookup (← rows deferred "readDecls" 4) #[name `declExt, name `A, name `f])
    (← lookup decls #[name `declExt, name `f]) "K4 deferred output-time entry read"
  absent (← rows deferred "readStates" 2) #[name `declExt]
  absent (← rows deferred "readModules" 3) #[name `declExt, name `A]
  let _ ← compile dir "C" r##"import B
open Lean
run_cmd do
  let env ← getEnv
  let some b := env.getModuleIdx? `B | throwError "missing B module"
  let #[value] := delayedExt.getModuleEntries env b | throwError "expected B's single thunk"
  unless value.get == 19 do throwError "wrong deserialized thunk value"
"##

  -- K8: class-specific synthesis must not record a whole-state instance/class/matcher read.
  let classSource := importer r##"example : FixtureClass.token = 73 := rfl
run_cmd Elab.Command.liftTermElabM do
  let value ← Meta.synthInstance (mkConst `FixtureClass)
  unless value.getAppFn.constName? == some `fixtureInst do throwError "wrong synthesized instance"
"##
  let byClass ← compile dir "B" classSource
  let firstUsage ← IO.FS.readFile (dir / "B.usage")
  let _ ← compile dir "B" classSource
  require (firstUsage == (← IO.FS.readFile (dir / "B.usage")))
    "identical independent compiles wrote different usage bytes"
  let ri ← rows byClass "readInstances" 2
  checkEqual (← lookup ri #[name `FixtureClass])
    (← pairDigest #[(`A, ← lookup insts #[name `FixtureClass])]) "K8 instance-class digest"
  absent ri #[name `OtherClass]
  noCoarse byClass

  -- A's entry is deserialized data, not a call to a definition that recreates it in B.
  let withReference ← compile dir "B" <| importer r##"run_cmd do
  let env ← getEnv
  let some i := env.getModuleIdx? `A | throwError "missing A module"
  let #[p] := payloadExt.getModuleEntries env i | throwError "wrong payload count"
  let independent ← makePayload
  unless p.string == independent.string && p.name == independent.name &&
      p.nat == independent.nat && p.array == independent.array &&
      p.bytes == independent.bytes && p.scalars.wide == independent.scalars.wide &&
      p.expr == independent.expr && p.thunk.get == (23, "thunk") &&
      p.task.get == (23, "task") && (← p.ref.get) == (23, "ref") do
    throwError "loaded payload changed value"
  unless ← checkChanges p do throwError "loaded object digest ignores changed data"
  let spare := p.array.foldl (fun a x => a.push x) (Array.mkEmpty 64)
  let spareBytes := p.bytes.data.foldl (fun a x => a.push x) (ByteArray.emptyWithCapacity 64)
  unless ModuleUsage.objDigest p.array == ModuleUsage.objDigest spare &&
      ModuleUsage.objDigest p.bytes == ModuleUsage.objDigest spareBytes do
    throwError "object digest includes spare capacity"
  let before ← IO.FS.readFile "A.objects.json"
  let rebuilt := (payloadDigests independent).compress
  let loaded := (payloadDigests p).compress
  unless loaded == before && loaded == rebuilt do
    throwError "object digests differ across .olean serialization: {before} / {loaded} / {rebuilt}"
"##
  checkEqual (← field withReference "noskip") (.bool true) "reference-bearing module read is unvouched"
  checkEqual (← lookup mods #[name `payloadExt]) (toJson unvouchedDigest.hex)
    "provider marker for a serializable reference"

  for body in [
      "run_cmd do\n  unless (payloadExt.getState (← getEnv)).size == 1 do throwError \"wrong payload state\"\n",
      "run_cmd do\n  let state := payloadExt.toEnvExtension.getState (← getEnv)\n  unless state.importedEntriesRaw.any (fun es => !es.isEmpty) do throwError \"missing wrapper entries\"\n",
      "run_cmd modifyEnv fun env => refScopeExt.activateScoped env `ReferenceScope\n",
      "run_cmd do\n  let env ← getEnv\n  let some i := env.getModuleIdx? `A | throwError \"missing A\"\n  unless !env.header.moduleData[i.toNat]!.entries.isEmpty do throwError \"missing module entries\"\n"] do
    let usage ← compile dir "B" <| importer body
    checkEqual (← field usage "noskip") (.bool true) "selected reference-bearing observation is unvouched"
  let plain ← compile dir "B" <| importer
    "run_cmd modifyEnv fun env => refScopeExt.activateScoped env `PlainScope\n"
  -- `refScopeExt` is the workspace's own registration (strict policy): B's import records every one of its imported
  -- entries, the reference in `ReferenceScope` included, so even a scope with no reference disables cutoff.
  checkEqual (← field plain "noskip") (.bool true)
    "a workspace scoped extension's import records its reference in another namespace, so it disables cutoff"

/-- Controlled proof annotations must affect exact observations, not semantic own. -/
def theoremProvider (binder kind : String) (marker : Nat) : String :=
  (r##"import Lean
open Lean
run_cmd Lean.Elab.Command.liftCoreM do
  let value := mkLambda `BINDER .KIND (mkConst ``Nat) (mkConst ``True.intro)
  let value := mkMData (({} : KVMap).setNat `observation MARKER) value
  addDecl <| .thmDecl {
    name := `observed
    levelParams := []
    type := mkForall `n .default (mkConst ``Nat) (mkConst ``True)
    value
  }
"##).replace "BINDER" binder |>.replace "KIND" kind |>.replace "MARKER" (toString marker)

def theoremReader : String := "open Lean\n" ++ objDigestShim ++ r##"run_cmd do
  let n := Name.str .anonymous ("observ" ++ "ed")
  let some ci := (← getEnv).find? n | throwError "missing observed theorem"
  let .thmInfo info := ci | throwError "expected a theorem"
  let .mdata data (.lam binder _ _ kind) := info.value | throwError "missing proof annotations"
  logInfo s!"proof annotation: {binder}, implicit={kind.isImplicit}, marker={data.getNat `observation}"
  let some exact := ModuleUsage.objDigest ci | throwError "unexpected reference in theorem data"
  IO.FS.writeFile "loaded.theorem" exact.hex
"##

#eval show IO Unit from IO.FS.withTempDir fun dir => do
  let a0 ← compile dir "ProofA" (theoremProvider "left" "default" 0)
  let semantic ← lookup (← rows a0 "own" 2) #[name `observed]
  let initialExact ← lookup (← rows a0 "ownTheorems" 2) #[name `observed]
  let mut previous := initialExact
  for (binder, kind, marker) in [("left", "default", 0), ("right", "default", 0),
      ("right", "implicit", 0), ("right", "implicit", 1)] do
    let a ← compile dir "ProofA" (theoremProvider binder kind marker)
    checkEqual (← lookup (← rows a "own" 2) #[name `observed]) semantic "semantic theorem own"
    let exact ← lookup (← rows a "ownTheorems" 2) #[name `observed]
    if binder != "left" then
      require (exact != previous) "exact theorem digest ignored a changed proof annotation"
    previous := exact
    let b ← compile dir "ProofB" ("import ProofA\n" ++ theoremReader)
    checkEqual (← lookup (← rows b "found" 3) #[name `ProofA, name `observed])
      (← theoremObservation semantic exact) "K1 combined theorem observation"
    checkEqual (.str (← IO.FS.readFile (dir / "loaded.theorem"))) exact "loaded exact theorem digest"
    let folded ← compile dir "ProofB" r##"import ProofA
open Lean
run_cmd do
  let n := Name.str .anonymous ("observ" ++ "ed")
  let seen := (← getEnv).constants.fold (init := false) fun seen k _ => seen || k == n
  unless seen do throwError "fold missed observed"
"##
    checkEqual (← field folded "foundAll")
      (← pairDigest #[(`ProofA, ← moduleObservation a)]) "K3 exact theorem observation"
  -- A name the module also uses as a term keeps its exact row alone: `used` compares the semantic digest, which a
  -- proof annotation the reader sees does not change.
  let used ← compile dir "ProofB" ("import ProofA\nexample : Nat → True := observed\n" ++ theoremReader)
  checkEqual (← lookup (← rows used "found" 3) #[name `ProofA, name `observed])
    (← exactObservation previous) "exact row of a name also used as a term"
  -- So does a name that a used node's proof refers to.
  let a1 ← compile dir "ProofA" (theoremProvider "right" "implicit" 1 ++ "\ntheorem user : Nat → True := observed\n")
  let exact1 ← lookup (← rows a1 "ownTheorems" 2) #[name `observed]
  let reached ← compile dir "ProofB" ("import ProofA\nexample : Nat → True := user\n" ++ theoremReader)
  checkEqual (← lookup (← rows reached "found" 3) #[name `ProofA, name `observed])
    (← exactObservation exact1) "exact row of a name a used node reaches"

end ModuleUsageReads
