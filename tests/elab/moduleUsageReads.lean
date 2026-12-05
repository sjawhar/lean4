import Lean
/-!
LINUX-2693: compile real non-module-system imports with `--usage`, compare each imported-read
record with its provider's own record, check public callbacks that read imported state without
getters, and round-trip structural digests (including thunks, tasks and refs) through `.olean`.
All generated files live in a private temporary directory.

The v15 JSON contract used here has flat rows, with the digest last:
`found`: module/name/digest; `readDecls`: extension/module/name/digest;
`readModules`: extension/module/digest; `readScopes`: extension/namespace/digest;
`readStates`: extension/digest; `readInstances`: class/digest.
Own rows are `extDecls`: extension/name/digest; `extMods`: extension/digest;
`extScopes`: extension/namespace/digest; `extInsts`: class/digest.
`foundAll` is null when unused, otherwise the digest of import-order module/digest pairs.
The closure-valued records use that same pair encoding, restricted to modules with entries.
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

def pairDigest (pairs : Array (Name × Json)) : IO Json := do
  let pairs ← pairs.mapM fun (n, j) => do
    let s ← IO.ofExcept j.getStr?
    let some d := Digest.ofHex? s | throw <| IO.userError s!"invalid digest {s}"
    return (n, d)
  return toJson <| (({} : Enc).array pairs fun e (n, d) => e.name n |>.digest d).finish.hex

def checkEqual (actual expected : Json) (label : String) : IO Unit :=
  require (actual == expected) s!"{label}: expected {expected.compress}, got {actual.compress}"

def attrs : String := r##"import Lean
open Lean
initialize declExt : MapDeclarationExtension Nat ← mkMapDeclarationExtension `declExt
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
initialize callbackExt : PersistentEnvExtension Nat Nat Nat ← registerPersistentEnvExtension {
  name := `callbackExt
  mkInitial := pure 0
  addImportedFn := fun ess => pure <| ess.foldl (fun n xs => xs.foldl (· + ·) n) 0
  addEntryFn := (· + ·)
  exportEntriesFn := fun n => if n == 0 then #[] else #[n]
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
def payloadDigests (p : Payload) : Json := Json.mkObj [
  ("string", toJson (ModuleUsage.objDigest p.string).hex),
  ("name", toJson (ModuleUsage.objDigest p.name).hex),
  ("nat", toJson (ModuleUsage.objDigest p.nat).hex),
  ("array", toJson (ModuleUsage.objDigest p.array).hex),
  ("bytes", toJson (ModuleUsage.objDigest p.bytes).hex),
  ("scalars", toJson (ModuleUsage.objDigest p.scalars).hex),
  ("expr", toJson (ModuleUsage.objDigest p.expr).hex),
  ("thunk", toJson (ModuleUsage.objDigest p.thunk).hex),
  ("task", toJson (ModuleUsage.objDigest p.task).hex),
  ("ref", toJson (ModuleUsage.objDigest p.ref).hex),
  ("nested", toJson (ModuleUsage.objDigest p).hex)]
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
    d p.thunk != d changedThunk && d p != d { p with thunk := changedThunk } &&
    d p.task != d changedTask && d p != d { p with task := changedTask } &&
    d p.ref != d changedRef && d p != d { p with ref := changedRef }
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
  modifyEnv fun env => callbackExt.addEntry env 13
  let p ← liftIO makePayload
  let independent ← liftIO makePayload
  unless payloadDigests p == payloadDigests independent do
    throwError "independently allocated equal payloads have different digests"
  unless ← liftIO <| checkChanges p do throwError "object digest ignores a changed field"
  liftIO <| IO.FS.writeFile "A.objects.json" (payloadDigests p).compress
  modifyEnv fun env => payloadExt.addEntry env p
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
  let aDigest ← field a "moduleDigest"
  let docExt := name `Lean.docStringExt
  let matcherExt := name `Lean.Meta.Match.Extension.extension

  -- Import setup and audited output probes must not manufacture reads without user callbacks.
  let _ ← compile dir "Trivial" "import Lean\n"
  let trivial ← compile dir "B" "import Trivial\n"
  checkEqual (← field trivial "foundAll") .null "trivial importer foundAll"
  for key in ["readDecls", "readModules", "readScopes", "readStates", "readInstances"] do
    checkEqual (← field trivial key) (.arr #[]) s!"trivial importer {key}"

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
    (← pairDigest #[(`Attr, ← field attr "moduleDigest"), (`A, aDigest)]) "K3 closure digest"

  -- K4: hit and miss are keyed by the extension and defining module, not just the name.
  let byDecl ← compile dir "B" <| importer r##"run_cmd do
  let env ← getEnv
  unless (← findDocString? env `f) == some "the provider's documented value" do
    throwError "wrong imported docstring"
  unless declExt.find? env `f == some 19 do throwError "wrong declaration entry"
  unless (declExt.find? env `g).isNone && (declExt.find? env `matcher).isNone do
    throwError "missing-entry lookup returned a value"
  let some ranges ← findDeclarationRanges? `f | throwError "missing declaration range"
  unless ranges.range.pos.line == 5 do throwError "wrong declaration range"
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
  let structReads ← rows byDecl "found" 3
  checkEqual (← lookup structReads #[name `A, name `Shape])
    (← lookup own #[name `Shape]) "digested per-declaration K1"
  noCoarse byDecl

  -- K5: compare the importer's load-time digest with the provider's private-level entries.
  let byModule ← compile dir "B" <| importer r##"run_cmd do
  let env ← getEnv
  let some i := env.getModuleIdx? `A | throwError "missing A module"
  unless stateExt.getModuleEntries env i == #[11] do throwError "wrong module entries"
  let matchers := Meta.Match.Extension.extension.getModuleEntries env i
  unless matchers.any (·.name == `matcher.match_1) do
    throwError "missing imported matcher entry"
  let some docs := getModuleDoc? env `A | throwError "missing module docs"
  unless docs.size == 1 && docs[0]!.doc.contains "Provider module documentation." do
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

  -- K6 also covers a public callback's input, even when B never calls a state getter.
  let callbackDigest ← pairDigest #[(`A, ← lookup mods #[name `callbackExt])]
  let callbacks : List (String × String × Nat) := [
    ("addEntry", "run_cmd modifyEnv fun env => callbackExt.addEntry env 1\n", 14),
    ("modifyState", "run_cmd modifyEnv fun env => callbackExt.modifyState env (· + 1)\n", 14),
    ("EnvExtension.modifyState", r##"run_cmd modifyEnv fun env =>
  callbackExt.toEnvExtension.modifyState env fun s => { s with state := s.state + 1 }
"##, 14),
    ("exportedEntries", r##"run_cmd do
  unless (callbackExt.exportedEntries (← getEnv)).private == #[13] do
    throwError "wrong public export callback value"
"##, 13)]
  for (label, body, expected) in callbacks do
    let usage ← compile dir "B" <| importer body
    checkEqual (← lookup (← rows usage "readStates" 2) #[name `callbackExt])
      callbackDigest s!"K6 {label} callback input"
    let _ ← compile dir "C" s!"import B\nopen Lean\nrun_cmd do
  let env ← getEnv
  let some i := env.getModuleIdx? `B | throwError \"missing B module\"
  unless callbackExt.getModuleEntries env i == #[{expected}] do
    throwError \"wrong callback result exported by B\"
"

  -- No command reads callbackExt in B. Its automatic exporter still consumes imported sigma.
  let automatic ← compile dir "B" "import A\n"
  checkEqual (← lookup (← rows automatic "readStates" 2) #[name `callbackExt])
    callbackDigest "K6 automatic export callback input"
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
  let _ ← compile dir "B" <| importer r##"run_cmd do
  let env ← getEnv
  let some i := env.getModuleIdx? `A | throwError "missing A module"
  let #[p] := payloadExt.getModuleEntries env i | throwError "wrong payload count"
  let independent ← liftIO makePayload
  unless p.string == independent.string && p.name == independent.name &&
      p.nat == independent.nat && p.array == independent.array &&
      p.bytes == independent.bytes && p.scalars.wide == independent.scalars.wide &&
      p.expr == independent.expr && p.thunk.get == (23, "thunk") &&
      p.task.get == (23, "task") && (← p.ref.get) == (23, "ref") do
    throwError "loaded payload changed value"
  unless ← liftIO <| checkChanges p do throwError "loaded object digest ignores changed data"
  let spare := p.array.foldl (fun a x => a.push x) (Array.mkEmpty 64)
  let spareBytes := p.bytes.data.foldl (fun a x => a.push x) (ByteArray.emptyWithCapacity 64)
  unless ModuleUsage.objDigest p.array == ModuleUsage.objDigest spare &&
      ModuleUsage.objDigest p.bytes == ModuleUsage.objDigest spareBytes do
    throwError "object digest includes spare capacity"
  let before ← liftIO <| IO.FS.readFile "A.objects.json"
  let rebuilt := (payloadDigests independent).compress
  let loaded := (payloadDigests p).compress
  unless loaded == before && loaded == rebuilt do
    throwError "object digests differ across .olean serialization: {before} / {loaded} / {rebuilt}"
"##

end ModuleUsageReads
