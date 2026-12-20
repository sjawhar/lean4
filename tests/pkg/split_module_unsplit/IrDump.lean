import Lean

/-!
Prints the compiler data of modules' build outputs for the split-versus-unsplit check
(`run_test.sh`): `lean --run IrDump.lean JOBS`, where each line of the file `JOBS` is `KIND PREFIX OUT`:
it writes to `OUT` the data `KIND` of the module whose outputs have the path `PREFIX` without extension
(`F/.lake/build/lib/lean/M`). `KIND` is one of:

* `ir-file`: the entries of the `.ir` that every `.ir` holds (IR declarations, initializers, package);
* `view-exported`: the compiler data that an importer which `meta import`s the module, and so loads
  its `.ir`, sees;
* `view-private`: the compiler data that an `import all` importer sees;
* `view-leanir`: the compiler data that a plain importer's `leanir` sees;
* `oracle`: the result of the compiler's LCNF checker, with type checking, over the module's exported
  LCNF code, and of resolving every constant that code names, in the environment that a plain
  importer's `leanir` imports (`oracle`);
* `synth-jump`: the same two checks of a synthetic declaration that names the private type `Two` of
  `Dep.Helper` only in a jump's type argument (`synthJumpCheck`);
* `upper-bound PREFIX UNSPLIT OUT`: every private kernel constant of `PREFIX.ir.sig` must equal the
  constant of the same name in `UNSPLIT.olean`, including its kind, universes, type and other fields;
* `public-types PREFIX UNSPLIT OUT`: compare exported public types and ordered universe names without
  renaming or hashing. Print and exclude only an unsafe-rec auxiliary that is missing from the split
  file, present unsplit, and owned by a deferred partial definition (original kind `.opaque`);
* `axioms-exported`, `axioms-server`, `axioms-private`: the axiom entries (`exportedAxiomsExt`) of the
  `.olean` part at that level, one `NAME ↦ AXIOMS` per line.

A line `plant-drop PREFIX NAME DST` writes the IR files of the module with outputs `PREFIX` to `DST`,
without the constant `NAME` in the `.ir.sig`: the planted control of the oracle.
A line `plant-late PREFIX DST` adds an exported declaration with an early checker failure and a
private type used only by a later expression, for the shared-failure corruption control.
A line `plant-level-order PREFIX NAME DST` reverses a public placeholder's universe parameter list
in a copy of its exported `.olean`, leaving its type unchanged.
A line `plant-aux-type PREFIX NAME DST` changes a non-deferred owner's unsafe-rec auxiliary type
in a copy of its exported `.olean`, so that an overly broad exclusion fails its control.
A line `plant-present-aux PREFIX UNSPLIT NAME DST` copies an unsplit unsafe-rec auxiliary into a
split exported file with the wrong type, so a present excluded-owner auxiliary is still compared.

A view takes each file the import loader takes for that importer (`dumpOne`), and each extension's
entries as the compiler's lookups read them (`dumpView`). Only the compared extensions are printed
(`isCompilerExt`), each as a line with its name, followed by its distinct entries, sorted, for the
extensions this program renders, or by its entry count for the others.
-/

open Lean Compiler

/-- The extensions this program compares: the compiler's (`irCompilerExtNames`), which an importer of
a split module takes from the `.ir.sig` or `.ir` where it loads them, and those that every `.ir` holds
(`irFileExtNames`). -/
def isCompilerExt (ext : Name) : Bool :=
  (irCompilerExtNames ()).contains ext || (irFileExtNames ()).contains ext

def renderParam (p : LCNF.Param pu) : String :=
  s!"({p.binderName} : {p.type}{if p.borrow then " @&" else ""})"

/-- A function summary (`UnreachableBranches.Value`) as text, with the alternatives of a choice sorted. -/
partial def renderValue : LCNF.UnreachableBranches.Value → String
  | .bot => "⊥"
  | .top => "⊤"
  | .ctor i vs => if vs.isEmpty then toString i else s!"({i} {" ".intercalate (vs.toList.map renderValue)})"
  | .choice vs => s!"({" | ".intercalate ((vs.map renderValue).toArray.qsort (· < ·)).toList})"

/-- The entry `e` of extension `ext` as text, or `none` for an extension compared by its count. -/
unsafe def renderText (env : Environment) (ext : Name) (e : EnvExtensionEntry) : IO (Option String) := do
  let s := ext.toString
  if ext == IR.declMapExt.name then
    return some (toString (unsafeCast e : IR.Decl))
  if ext == LCNF.impureSigExt.name then
    let s : LCNF.Signature .impure := unsafeCast e
    return some s!"{s.name} {s.levelParams} {" ".intercalate (s.params.map renderParam).toList} : {s.type} safe={s.safe}"
  for (extName, phase) in [(LCNF.baseExt.name, LCNF.Phase.base), (LCNF.monoExt.name, .mono)] do
    if ext == extName then
      let d : LCNF.Decl .pure := unsafeCast e
      try
        return some (toString (← (LCNF.ppDecl' d phase).toIO' { fileName := "", fileMap := default } { env }))
      catch _ =>
        return some s!"{d.name} (not printable)"
  if ext == regularInitAttr.ext.name || ext == `Lean.builtinInitAttr || ext == implementedByAttr.ext.name ||
      s.endsWith "exportAttr" then
    let (d, i) : Name × Name := unsafeCast e
    return some s!"{d} ↦ {i}"
  if s.endsWith "externAttr" then
    let (d, x) : Name × ExternAttrData := unsafeCast e
    let entry : ExternEntry → String
      | .adhoc b => s!"adhoc {b}"
      | .inline b p => s!"inline {b} {p}"
      | .standard b f => s!"standard {b} {f}"
      | _ => "opaque"
    return some s!"{d} ↦ {x.entries.map entry}"
  if ext == specializeAttr.ext.name then
    let (d, ps) : Name × Array Nat := unsafeCast e
    return some s!"{d} ↦ {ps}"
  if ext == LCNF.monoTypeExt.name || s.endsWith "impureTypeExt" then
    let (d, t) : Name × Expr := unsafeCast e
    return some s!"{d} : {t}"
  if s.endsWith "specCacheExt" then
    -- `Specialize.CacheEntry`: its key and the name of the specialization
    let (k, d) : Expr × Name := unsafeCast e
    return some s!"{k} ↦ {d}"
  -- extensions whose entries are declaration names (tags)
  if s.endsWith "metaExt" || s.endsWith "declMetaExt" || s.endsWith "taggedReturnAttr" ||
      ext == noncomputableExt.name || ext == nospecializeAttr.ext.name ||
      ext == weakSpecializeAttr.ext.name || ext == neverExtractAttr.ext.name ||
      ext == IR.UnboxResult.unboxAttr.ext.name then
    return some (toString (unsafeCast e : Name))
  if s.endsWith "modPkgExt" then
    return some (toString (unsafeCast e : Option String))
  if ext == inlineAttrs.ext.name then
    let (d, k) : Name × InlineAttributeKind := unsafeCast e
    let k := match k with
      | .inline => "inline" | .noinline => "noinline" | .macroInline => "macro_inline"
      | .inlineIfReduce => "inline_if_reduce" | .alwaysInline => "always_inline"
    return some s!"{d} ↦ {k}"
  if s.endsWith "functionSummariesExt" then
    let (d, v) : Name × LCNF.UnreachableBranches.Value := unsafeCast e
    return some s!"{d} ↦ {renderValue v}"
  if s.endsWith "trivialStructureInfoExt" || s.endsWith "TrivialStructureInfoExt" then
    let (d, i) : Name × Option LCNF.TrivialStructureInfo := unsafeCast e
    return some <| match i with
      | some i => s!"{d} ↦ {i.ctorName} {i.numParams} {i.fieldIdx}"
      | none => s!"{d} ↦ none"
  if s.endsWith "ctorLayoutExt" then
    let (d, l) : Name × LCNF.CtorLayout := unsafeCast e
    let c := l.ctorInfo
    let field : LCNF.CtorFieldInfo → String
      | .erased => "erased" | .void => "void" | .usize i => s!"usize@{i}"
      | .object i t => s!"obj@{i}:{t}" | .scalar sz o t => s!"scalar#{sz}@{o}:{t}"
      | .spilled depth i t => s!"obj@{depth}.{i}:{t}"
    return some s!"{d} ↦ {c.name} {c.cidx} {c.size} {c.usize} {c.ssize} {l.fieldInfo.toList.map field}"
  if ext == LCNF.specExtension.name then
    let x : LCNF.SpecEntry := unsafeCast e
    return some s!"{x.declName} ↦ {repr x.paramsInfo} {x.alreadySpecialized}"
  return none

/--
The extensions whose lookups read the `.ir` side's entry of a declaration before the `.olean`'s
(`LCNF.findExtEntry?`); the lookups of the others read the `.olean` only, except `regularInitAttr`,
whose lookup takes both (`InitAttr.lean`).
-/
def isIRFirstExt (ext : Name) : Bool :=
  ext == IR.declMapExt.name || ext == LCNF.baseExt.name || ext == LCNF.monoExt.name ||
    ext == LCNF.impureSigExt.name || ext == LCNF.specExtension.name ||
    ext.toString.endsWith "functionSummariesExt"

/-- The entry `e` of extension `ext` as text, with the declaration it is keyed by, or `none` for an
extension compared by its count. -/
unsafe def render (env : Environment) (ext : Name) (e : EnvExtensionEntry) : IO (Option (Name × String)) := do
  let some s ← renderText env ext e | return none
  -- only the entries of `isIRFirstExt` extensions are keyed; the others may not even be objects
  unless isIRFirstExt ext do return some (.anonymous, s)
  let k : Name :=
    if ext == IR.declMapExt.name then (unsafeCast e : IR.Decl).name
    else if ext == LCNF.impureSigExt.name then (unsafeCast e : LCNF.Signature .impure).name
    else if ext == LCNF.baseExt.name || ext == LCNF.monoExt.name then (unsafeCast e : LCNF.Decl .pure).name
    -- `functionSummariesExt` (`Name × Value`) and `specExtension` (`SpecEntry`): the name comes first
    else (unsafeCast e : Name × Unit).1
  return some (k, s)

/-- A part of a module's files: the parts read together, the part to use, and the extensions to take
from it. -/
abbrev Source := Array System.FilePath × Nat × (Name → Bool)

/--
The compiler data an importer sees, as its lookups read it: the module data it imports (`moduleSide`,
`ImportedModule.mainModule?`) and the IR data it imports (`irSide`, `ImportedModule.irData?`). For an
extension whose lookups read the IR data first (`isIRFirstExt`), each declaration's entry from the IR
data, else from the module data; for `regularInitAttr`, the entries of both; for every other
extension, the module data's, the only one its lookups read.
-/
unsafe def dumpView (env : Environment) (irSide moduleSide : Array Source) (out : String) :
    IO Bool := do
  let mut lines : Std.HashMap Name (Std.HashMap String Unit) := {}
  let mut seen : Std.HashMap Name (Std.HashMap Name Unit) := {}
  let mut counts : Std.HashMap Name Nat := {}
  for ((parts, pick, keep), isIR) in irSide.map (·, true) ++ moduleSide.map (·, false) do
    for f in parts do
      unless ← f.pathExists do
        IO.eprintln s!"missing {f}"; return false
    let data ← readModuleDataParts parts
    let some (mod, _) := data[pick]? | return false
    for (ext, es) in mod.entries do
      unless keep ext && isCompilerExt ext && !es.isEmpty do continue
      let irFirst := isIRFirstExt ext
      unless irFirst || ext == regularInitAttr.ext.name || !isIR do continue
      for e in es do
        match ← render env ext e with
        | some (k, s) =>
          if irFirst then
            if (seen.getD ext {}).contains k then continue
            seen := seen.insert ext ((seen.getD ext {}).insert k ())
          lines := lines.insert ext ((lines.getD ext {}).insert s ())
        | none => counts := counts.insert ext (counts.getD ext 0 + 1)
  let h ← IO.FS.Handle.mk out .write
  let exts := (lines.toArray.map (·.1) ++ counts.toArray.map (·.1)).qsort (·.toString < ·.toString)
  for ext in exts do
    if let some ls := lines[ext]? then
      h.putStrLn s!"ext {ext} {ls.size}"
      for l in (ls.toArray.map (·.1)).qsort (· < ·) do
        h.putStrLn s!"  {l}"
    else
      h.putStrLn s!"ext {ext} count {counts.getD ext 0}"
  return true

/-- Whether the `.ir.sig` at `f` is one that `leanir` wrote; `lean` writes a placeholder. -/
unsafe def isRealSig (f : System.FilePath) : IO Bool := do
  unless ← f.pathExists do return false
  let data ← readModuleDataParts #[f]
  return data[0]?.any (·.1.isModule)

/-- The data `kind` of the module with outputs `pfx`, as the import loader composes it
(`ImportedModule.irFileView?`, `compilerData?`, `mainModule?` and `irData?`). -/
unsafe def dumpOne (env : Environment) (kind pfx out : String) : IO Bool := do
  let file (ext : String) : System.FilePath := pfx ++ ext
  let irFile := irFileExtNames ()
  let listed := irCompilerExtNames ()
  let all : Name → Bool := fun _ => true
  let ir : Array System.FilePath := #[file ".ir.sig", file ".ir"]
  let sig : Array System.FilePath := #[file ".ir.sig"]
  let olean : Array System.FilePath := #[file ".olean"]
  -- a non-module file has the `.olean` alone, at every level, and no IR files
  let isModule ← (file ".ir.sig").pathExists
  let irSide (keep : Name → Bool) : Array Source := if isModule then #[(ir, 1, keep)] else #[]
  let (oleanPrivate, privatePick) : Array System.FilePath × Nat :=
    if isModule then (#[file ".olean", file ".olean.server", file ".olean.private"], 2) else (olean, 0)
  -- where `leanir` wrote the IR files, an importer that loads them takes the compiler's extensions
  -- from them
  let realSig ← isRealSig (file ".ir.sig")
  let moduleData (oleanParts : Array System.FilePath) (pick : Nat) (irParts : Array System.FilePath)
      (irPick : Nat) : Array Source :=
    if realSig then #[(oleanParts, pick, (!listed.contains ·)), (irParts, irPick, listed.contains)]
    else #[(oleanParts, pick, all)]
  match kind with
  | "ir-file" => dumpView env (irSide irFile.contains) #[] out
  | "view-exported" =>
    -- a `meta import`, which loads the `.ir`
    dumpView env (irSide irFile.contains ++
        if realSig then #[(sig, 0, (!irFile.contains ·))] else #[])
      (moduleData olean 0 sig 0) out
  | "view-private" =>
    -- an `import all`
    dumpView env (irSide all) (moduleData oleanPrivate privatePick ir 1) out
  | "view-leanir" =>
    -- a plain import in `leanir`, which reads the `.ir.sig`, or the `.olean` where `lean` wrote a
    -- placeholder `.ir.sig` (`oleanIRData?`)
    dumpView env (if realSig then #[(sig, 0, all)] else #[(olean, 0, all)])
      (moduleData olean 0 sig 0) out
  | "axioms-exported" | "axioms-server" | "axioms-private" => do
    -- the axiom entries (`exportedAxiomsExt`) of the `.olean` part at this level, one per line; a
    -- non-module file has the `.olean` alone
    let parts ← oleanPrivate.filterM (·.pathExists)
    let pick := min (parts.size - 1) <| match kind with | "axioms-exported" => 0 | "axioms-server" => 1 | _ => 2
    let data ← readModuleDataParts parts
    let some (part, _) := data[pick]? | return false
    let h ← IO.FS.Handle.mk out .write
    -- the extension is private to its module, so its name is mangled
    let some (_, es) := part.entries.find? (privateToUserName ·.1 == `Lean.exportedAxiomsExt) | return true
    for e in es do
      let (n, axs) : Name × Array Name := unsafeCast e
      h.putStrLn s!"{n} ↦ {axs}"
    return true
  | _ => do IO.eprintln s!"unknown kind '{kind}'"; return false

/-- The name of the module whose build outputs are `pfx` (`F/.lake/build/lib/lean/M`), and the search
path that finds it and its imports: the library directories of the fixture `F` and of its package
`dep`, where it has one. -/
def moduleOf (pfx : String) : IO (Name × List System.FilePath) := do
  let [dir, mod] := pfx.splitOn "/.lake/build/lib/lean/"
    | throw <| .userError s!"not the path of a module's build outputs: {pfx}"
  let modName := (mod.splitOn "/").foldl Name.mkStr .anonymous
  let dir : System.FilePath := dir
  let fixture := if dir.fileName == some "dep" then dir.parent.getD dir else dir
  let sp ← [fixture / ".lake" / "build" / "lib" / "lean", fixture / "dep" / ".lake" / "build" / "lib" / "lean"]
    |>.filterM (·.pathExists)
  return (modName, sp)

/-- The environment that a plain importer's `leanir` imports for the module whose build outputs are
`pfx`: the `.ir.sig` that `leanir` wrote, else the `.olean`. -/
unsafe def importForLeanIR (pfx : String) : IO (Name × Environment) := do
  let (modName, sp) ← moduleOf pfx
  initSearchPath (← findSysroot) sp
  let imports := #[{ module := modName : Import }]
  let env ← withImporting do
    let (_, s) ← importModulesCore (globalLevel := .exported) (loadIRSig := true) imports |>.run
    finalizeImport (leakEnv := true) (loadExts := false) (level := .exported) (loadIRSig := true) s
      imports {}
  return (modName, env)

/--
The constants that the LCNF declaration `d` names anywhere: in its type and its parameters' types,
and in its code, which LCNF's own conversion to an expression (`Code.toExpr`) renders with every type,
value and argument, those of jumps included, read by a generic expression walk (`Expr.forEach`:
constants and projections' structures), plus the inductive types and result types of its `cases`,
which that conversion leaves out, read with LCNF's generic code visitor (`Code.forM`). Neither is
`leanir`'s own scan (`lcnfDeclConsts`), whose omissions this check is to catch. The markers of the
conversion (`cases`) are left out.
-/
def namedConsts (d : LCNF.Decl .pure) : IO (Array Name) := do
  let mut exprs : Array Expr := #[d.type] ++ d.params.map (·.type)
  if let .code c := d.value then
    exprs := exprs.push c.toExpr
    let go : StateM (Array Expr) Unit := c.forM fun
      | .cases cs => modify (·.push (mkConst cs.typeName) |>.push cs.resultType)
      | _ => pure ()
    exprs := exprs ++ (go.run #[]).2
  let acc ← IO.mkRef ({} : Std.HashSet Name)
  for e in exprs do
    e.forEach fun
      | .const n _ => acc.modify (·.insert n)
      | .proj s _ _ => acc.modify (·.insert s)
      | _ => pure ()
  return ((← acc.get).erase `cases).toArray.qsort Name.lt

/-- Whether `env` knows `n` in a form the compiler resolves: a kernel constant, an LCNF declaration of
either pure phase, or an impure signature. -/
def resolves (env : Environment) (n : Name) : Bool :=
  env.contains n || (LCNF.getDeclCore? env LCNF.baseExt n).isSome ||
    (LCNF.getDeclCore? env LCNF.monoExt n).isSome || (LCNF.getSigCore? env LCNF.impureSigExt n).isSome

/-- Runs the LCNF checker, with type checking, on `d` in `env` at `phase`: `none`, or the message. -/
unsafe def checkDecl (env : Environment) (phase : LCNF.Phase) (d : LCNF.CompilerM (LCNF.Decl .pure)) :
    IO (Option String) := do
  let opts := LCNF.compiler.checkTypes.set {} true
  let check : LCNF.CompilerM Unit := do
    let d ← (← d).internalize
    d.check
  try
    Core.CoreM.toIO' (LCNF.CompilerM.run check (phase := phase))
      { fileName := "", fileMap := default, options := opts } { env }
    return none
  catch e =>
    return some ((toString e).replace "\n" " ")

/--
Checks every exported LCNF declaration of the module whose build outputs are `pfx`, in the environment
that a plain importer's `leanir` imports (`importForLeanIR`), two ways:

* with the compiler's LCNF checker and its type checking (`Decl.check`, `compiler.checkTypes`), which
  looks up the constants that the code applies, matches on and names in its types, so one that the
  importer lacks fails the check; it stops at a declaration's first failure. Writes `checked N` and
  one `fail PHASE NAME: MESSAGE` per declaration with code that fails;
* by resolving every constant the declaration names (`namedConsts`, `resolves`), which does not stop
  at a failure. Writes `named N` and one `unresolved PHASE DECL NAME` per constant that `env` does not
  know.

A non-module file has no IR files and no such importer: nothing is checked.
-/
unsafe def oracle (pfx out : String) : IO Bool := do
  let h ← IO.FS.Handle.mk out .write
  unless ← (pfx ++ ".ir.sig" : System.FilePath).pathExists do
    h.putStrLn "checked 0"
    h.putStrLn "named 0"
    return true
  let (modName, env) ← importForLeanIR pfx
  let some modIdx := env.getModuleIdx? modName
    | IO.eprintln s!"module {modName} is not imported"; return false
  let mut checked := 0
  let mut named := 0
  for (phase, ext, label) in [(LCNF.Phase.base, LCNF.baseExt, "base"), (LCNF.Phase.mono, LCNF.monoExt, "mono")] do
    for d in ext.getModuleEntries env modIdx do
      for n in ← namedConsts d do
        named := named + 1
        unless resolves env n do
          h.putStrLn s!"unresolved {label} {d.name} {n}"
      unless d.value matches .code _ do continue
      checked := checked + 1
      if let some msg ← checkDecl env phase (pure d) then
        h.putStrLn s!"fail {label} {d.name}: {msg}"
  h.putStrLn s!"checked {checked}"
  h.putStrLn s!"named {named}"
  return true

/--
A synthetic LCNF declaration `synthJump (n : Nat) : Nat` whose only mention of `privT` is a type
argument of a jump: `jp k (α : Type) (x : Nat) : Nat := return x; jmp k [privT, n]`.
-/
def synthJump (privT : Name) : LCNF.CompilerM (LCNF.Decl .pure) := do
  let nat := mkConst ``Nat
  let n : LCNF.Param .pure ← LCNF.mkParam `n nat false
  let a : LCNF.Param .pure ← LCNF.mkParam `α (.sort 1) false
  let x : LCNF.Param .pure ← LCNF.mkParam `x nat false
  let jpType := Expr.forallE `α (.sort 1) (.forallE `x nat nat .default) .default
  let jp ← LCNF.mkFunDecl `k jpType #[a, x] (.return x.fvarId)
  return {
    name := `synthJump, levelParams := [], type := .forallE `n nat nat .default, params := #[n]
    value := .code (.jp jp (.jmp jp.fvarId #[.type (mkConst privT), .fvar n.fvarId]))
    inlineAttr? := none }

/-- The checker and the resolution of `oracle` on `synthJump` naming the private inductive type `Two`
of `Dep.Helper`, in the environment a plain importer's `leanir` imports for the build outputs `pfx`.
Writes `checker ok` or `checker fail: MESSAGE`, and one `unresolved NAME` per constant `env` does not
know. -/
unsafe def synthJumpCheck (pfx out : String) : IO Bool := do
  let h ← IO.FS.Handle.mk out .write
  let (_, env) ← importForLeanIR pfx
  let privT := mkPrivateNameCore `Dep.Helper `Two
  match ← checkDecl env .base (synthJump privT) with
  | none => h.putStrLn "checker ok"
  | some msg => h.putStrLn s!"checker fail: {msg}"
  let d ← Core.CoreM.toIO' (LCNF.CompilerM.run (synthJump privT))
    { fileName := "", fileMap := default } { env }
  for n in ← namedConsts d do
    unless resolves env n do
      h.putStrLn s!"unresolved {n}"
  return true

/-- A declaration with an early type error and a private constant mentioned only after that error. -/
def synthLateFailure (privT : Name) : LCNF.CompilerM (LCNF.Decl .pure) := do
  let nat := mkConst ``Nat
  let n : LCNF.Param .pure ← LCNF.mkParam `n nat false
  let bad ← LCNF.mkLetDecl `bad (mkConst ``String) (.fvar n.fvarId #[])
  return {
    name := `oracleLateFailure, levelParams := [], type := .forallE `n nat nat .default, params := #[n]
    value := .code (.let bad (.unreach (mkConst privT)))
    inlineAttr? := none }

/--
Adds the same synthetic exported LCNF declaration to a split or unsplit view, with an early checker
failure and a fresh private type used only by its later expression. For an unsplit module, its
exported `.olean` supplies the compiler entries that its placeholder `.ir.sig` does not hold.
-/
unsafe def plantLateFailure (pfx dst : String) : IO Bool := do
  let (modName, env) ← importForLeanIR pfx
  let privT := mkPrivateNameCore modName `OracleLateT
  let d ← Core.CoreM.toIO' (LCNF.CompilerM.run (synthLateFailure privT))
    { fileName := "", fileMap := default } { env }
  let data ← readModuleDataParts #[pfx ++ ".ir.sig", pfx ++ ".ir"]
  let some (sig, _) := data[0]? | return false
  let some (ir, _) := data[1]? | return false
  let sig ← if sig.isModule then pure sig else do
    let olean ← readModuleDataParts #[pfx ++ ".olean"]
    let some (part, _) := olean[0]? | throw <| .userError s!"missing {pfx}.olean"
    pure part
  let c : ConstantInfo := .axiomInfo {
    name := privT, levelParams := [], type := .sort 1, isUnsafe := false }
  let (entries, found) := sig.entries.foldl (init := (#[], false)) fun (entries, found) (ext, es) =>
    if ext == LCNF.baseExt.name then
      (entries.push (ext, es.push (unsafeCast d)), true)
    else (entries.push (ext, es), found)
  let entries := if found then entries else entries.push (LCNF.baseExt.name, #[unsafeCast d])
  let sig := { sig with
    entries := entries
    constNames := sig.constNames.push privT
    constants := sig.constants.push c
    extraConstNames := sig.extraConstNames.push d.name }
  saveModuleDataParts (modName ++ `ir) #[(dst ++ ".ir.sig", sig), (dst ++ ".ir", ir)]
  return true

/-- The kind of a kernel constant. -/
def kindOf : ConstantInfo → String
  | .axiomInfo .. => "axiom" | .defnInfo .. => "def" | .thmInfo .. => "theorem"
  | .opaqueInfo .. => "opaque" | .quotInfo .. => "quot" | .inductInfo .. => "inductive"
  | .ctorInfo .. => "ctor" | .recInfo .. => "rec"

/-- Structural equality of kernel payloads, not just names or type hashes. Fewer are allowed. -/
unsafe def upperBound (pfx unsplit out : String) : IO Bool := do
  let h ← IO.FS.Handle.mk out .write
  unless ← (pfx ++ ".ir.sig" : System.FilePath).pathExists do
    h.putStrLn "checked 0"
    return true
  let sig ← readModuleDataParts #[pfx ++ ".ir.sig"]
  let other ← readModuleDataParts #[unsplit ++ ".olean"]
  let some (sig, _) := sig[0]? | return false
  let some (other, _) := other[0]? | return false
  let byName : Std.HashMap Name ConstantInfo := other.constants.foldl (fun m c => m.insert c.name c) {}
  let privateConsts := sig.constants.filter (isPrivateName ·.name)
  for c in privateConsts do
    unless byName[c.name]? == some c do
      h.putStrLn s!"mismatch {c.name} {kindOf c}: {if byName.contains c.name then "different payload" else "not exported unsplit"}"
  h.putStrLn s!"checked {privateConsts.size}"
  return true

/-- Public kernel signatures: type expressions and ordered universe names, independent of bodies. -/
unsafe def publicTypes (pfx unsplit out : String) : IO Bool := do
  let h ← IO.FS.Handle.mk out .write
  let data ← readModuleDataParts #[pfx ++ ".olean"]
  let other ← readModuleDataParts #[unsplit ++ ".olean"]
  let some (data, _) := data[0]? | return false
  let some (other, _) := other[0]? | return false
  -- A public file cannot create a deferred partial definition's unsafe-rec implementation. Permit
  -- only that missing split name; if the auxiliary is present, compare it normally.
  let deferred := data.entries.foldl (init := ({} : Std.HashSet Name)) fun s (ext, es) =>
    if privateToUserName ext == `Lean.splitPlaceholderExt then
      es.foldl (fun s e => s.insert (unsafeCast e : Name)) s
    else s
  let originalKinds := data.entries.foldl (init := ({} : Std.HashMap Name ConstantKind))
    fun m (ext, es) =>
      if privateToUserName ext == `Lean.privateConstKindsExt then
        es.foldl (fun m e => let (n, k) : Name × ConstantKind := unsafeCast e; m.insert n k) m
      else m
  let publicConsts (d : ModuleData) : Std.HashMap Name ConstantInfo :=
    d.constants.foldl (init := {}) fun m c =>
      if isPrivateName c.name then m else m.insert c.name c
  let a := publicConsts data
  let b := publicConsts other
  let names := (a.toArray ++ b.toArray).foldl (fun s (n, _) => s.insert n) ({} : Std.HashSet Name)
  let mut compared := 0
  for n in names.toArray.qsort Name.lt do
    if let some owner := isUnsafeRecName? n then
      if deferred.contains owner && originalKinds[owner]? == some .opaque &&
          a.contains owner && !a.contains n && b.contains n then
        h.putStrLn s!"excluded {n}: missing unsafe-rec auxiliary of deferred partial {owner}; body unavailable in public file"
        continue
    match a[n]?, b[n]? with
    | some c, some d =>
      compared := compared + 1
      unless c.levelParams == d.levelParams do
        h.putStrLn s!"mismatch {n} levels: split {c.levelParams}; unsplit {d.levelParams}"
      unless c.type == d.type do
        h.putStrLn s!"mismatch {n} type"
        h.putStrLn s!"  split: {c.type}"
        h.putStrLn s!"  unsplit: {d.type}"
    | some _, none => h.putStrLn s!"mismatch {n}: only exported split"
    | none, some _ => h.putStrLn s!"mismatch {n}: only exported unsplit"
    | none, none => unreachable!
  h.putStrLn s!"compared {compared} public types"
  return true

/-- An actual exported-file corruption that changes universe argument order, not a rendered dump. -/
unsafe def plantLevelOrder (pfx name dst : String) : IO Bool := do
  let (modName, _) ← moduleOf pfx
  let data ← readModuleDataParts #[pfx ++ ".olean"]
  let some (data, _) := data[0]? | return false
  let some i := data.constants.findIdx? (·.name.toString == name)
    | IO.eprintln s!"missing public constant {name}"; return false
  let .axiomInfo c := data.constants[i]!
    | IO.eprintln s!"{name} is not a public placeholder axiom"; return false
  if c.levelParams.reverse == c.levelParams then
    IO.eprintln s!"{name} has no distinguishable universe parameter order"
    return false
  let constants := data.constants.set! i (.axiomInfo { c with levelParams := c.levelParams.reverse })
  let data := { data with constants := constants }
  saveModuleDataParts modName #[(dst ++ ".olean", data)]
  return true

/-- A non-deferred recursive auxiliary must remain in the public-type comparison. -/
unsafe def plantAuxType (pfx name dst : String) : IO Bool := do
  let (modName, _) ← moduleOf pfx
  let data ← readModuleDataParts #[pfx ++ ".olean"]
  let some (data, _) := data[0]? | return false
  let some i := data.constants.findIdx? (·.name.toString == name)
    | IO.eprintln s!"missing auxiliary {name}"; return false
  let .defnInfo c := data.constants[i]!
    | IO.eprintln s!"{name} is not an auxiliary definition"; return false
  let constants := data.constants.set! i (.defnInfo { c with type := mkConst ``String })
  saveModuleDataParts modName #[(dst ++ ".olean", { data with constants := constants })]
  return true

/-- Copy an unsplit auxiliary into the split exported view with an intentionally wrong type. -/
unsafe def plantPresentAux (pfx unsplit name dst : String) : IO Bool := do
  let (modName, _) ← moduleOf pfx
  let data ← readModuleDataParts #[pfx ++ ".olean"]
  let other ← readModuleDataParts #[unsplit ++ ".olean"]
  let some (data, _) := data[0]? | return false
  let some (other, _) := other[0]? | return false
  let some aux := other.constants.find? (·.name.toString == name)
    | IO.eprintln s!"missing unsplit auxiliary {name}"; return false
  -- Preserve the real exported representation; the deliberate corruption is only its type.
  let bad : ConstantInfo ← match aux with
    | .axiomInfo c => pure (.axiomInfo { c with type := mkConst ``String })
    | .defnInfo c => pure (.defnInfo { c with type := mkConst ``String })
    | .opaqueInfo c => pure (.opaqueInfo { c with type := mkConst ``String })
    | _ => do IO.eprintln s!"unexpected kind of unsplit auxiliary {name}: {kindOf aux}"; return false
  let data := match data.constants.findIdx? (·.name == bad.name) with
    | some i => { data with constants := data.constants.set! i bad }
    | none => { data with
        constNames := data.constNames.push bad.name
        constants := data.constants.push bad }
  saveModuleDataParts modName #[(dst ++ ".olean", data)]
  return true

/-- Writes to `dst` (`.ir.sig` and `.ir`) the IR files of the module whose build outputs are `pfx`,
without the constant `name` in the `.ir.sig`. -/
unsafe def plantDrop (pfx name dst : String) : IO Bool := do
  let (modName, _) ← moduleOf pfx
  let data ← readModuleDataParts #[pfx ++ ".ir.sig", pfx ++ ".ir"]
  let some (sig, _) := data[0]? | return false
  let some (ir, _) := data[1]? | return false
  let keep := (sig.constNames.zip sig.constants).filter (·.1.toString != name)
  if keep.size == sig.constNames.size then
    IO.eprintln s!"{name} is not a constant of {pfx}.ir.sig"
    return false
  let sig := { sig with constNames := keep.map (·.1), constants := keep.map (·.2) }
  saveModuleDataParts (modName ++ `ir) #[(dst ++ ".ir.sig", sig), (dst ++ ".ir", ir)]
  return true

/-- Runs the jobs of the file `jobs`, one per line: `KIND PREFIX OUT` or `plant-drop PREFIX NAME DST`. -/
unsafe def mainUnsafe (args : List String) : IO UInt32 := do
  let [jobs] := args | IO.eprintln "usage: IrDump JOBS"; return 2
  initSearchPath (← findSysroot)
  let env ← mkEmptyEnvironment
  let mut ok := true
  for line in (← IO.FS.lines jobs) do
    let done ← match line.splitOn " " with
      | ["plant-drop", pfx, name, dst] => plantDrop pfx name dst
      | ["plant-late", pfx, dst] => plantLateFailure pfx dst
      | ["plant-level-order", pfx, name, dst] => plantLevelOrder pfx name dst
      | ["plant-aux-type", pfx, name, dst] => plantAuxType pfx name dst
      | ["plant-present-aux", pfx, unsplit, name, dst] => plantPresentAux pfx unsplit name dst
      | ["oracle", pfx, out] => oracle pfx out
      | ["synth-jump", pfx, out] => synthJumpCheck pfx out
      | ["upper-bound", pfx, unsplit, out] => upperBound pfx unsplit out
      | ["public-types", pfx, unsplit, out] => publicTypes pfx unsplit out
      | [kind, pfx, out] => dumpOne env kind pfx out
      | _ => pure true
    unless done do
      IO.eprintln s!"IrDump job failed: {line}"
      ok := false
  return if ok then 0 else 1

def main (args : List String) : IO UInt32 :=
  unsafe mainUnsafe args
