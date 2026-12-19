import Lean

/-!
Prints the compiler data of modules' build outputs for the split-versus-unsplit check
(`run_test.sh`): `lean --run IrDump.lean JOBS`, where each line of the file `JOBS` is `KIND PREFIX OUT`:
it writes to `OUT` the data `KIND` of the module whose outputs have the path `PREFIX` without extension
(`.lake/build/lib/lean/M`). `KIND` is one of:

* `ir-file`: the entries of the `.ir` that every `.ir` holds (IR declarations, initializers, package);
* `view-exported`: the compiler data that an importer which `meta import`s the module, and so loads
  its `.ir`, sees;
* `view-private`: the compiler data that an `import all` importer sees;
* `view-leanir`: the compiler data that a plain importer's `leanir` sees;
* `sig-consts`: the number of private declarations whose constant the `.ir.sig` that `leanir` wrote
  holds (`checked N`), and each of them whose IR it does not export (`leaked NAME`);
* `axioms-exported`, `axioms-server`, `axioms-private`: the axiom entries (`exportedAxiomsExt`) of the
  `.olean` part at that level, one `NAME ↦ AXIOMS` per line.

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

/-- The constants that the LCNF declaration `d` names, added to `s`: in its types, the declarations
and constructors it applies, and the inductive types it matches on or projects from. -/
partial def lcnfConsts (d : LCNF.Decl .pure) (s : Std.HashSet Name) : Std.HashSet Name :=
  let s := params d.params (typeConsts d.type s)
  match d.value with
  | .code c => code c s
  | _ => s
where
  typeConsts (e : Expr) (s : Std.HashSet Name) : Std.HashSet Name :=
    e.getUsedConstants.foldl (·.insert ·) s
  params (ps : Array (LCNF.Param .pure)) (s : Std.HashSet Name) : Std.HashSet Name :=
    ps.foldl (fun s p => typeConsts p.type s) s
  arg (s : Std.HashSet Name) : LCNF.Arg .pure → Std.HashSet Name
    | .type e _ => typeConsts e s
    | _ => s
  value (v : LCNF.LetValue .pure) (s : Std.HashSet Name) : Std.HashSet Name :=
    match v with
    | .const n _ args _ => args.foldl arg (s.insert n)
    | .proj t _ _ _ => s.insert t
    | .fvar _ args => args.foldl arg s
    | _ => s
  code (c : LCNF.Code .pure) (s : Std.HashSet Name) : Std.HashSet Name :=
    match c with
    | .let decl k => code k (value decl.value (typeConsts decl.type s))
    | .fun decl k _ => code k (code decl.value (typeConsts decl.type (params decl.params s)))
    | .jp decl k => code k (code decl.value (typeConsts decl.type (params decl.params s)))
    | .cases cs =>
      cs.alts.foldl (init := typeConsts cs.resultType (s.insert cs.typeName)) fun s alt =>
        match alt with
        | .alt ctor ps k _ => code k (params ps (s.insert ctor))
        | .default k => code k s
        | _ => s
    | .unreach t => typeConsts t s
    | _ => s

/-- `roots` with the constants of `byName` that the types of these name, transitively, and for an
inductive type its constructors and its mutual block, for a constructor its inductive type. -/
def closeConsts (byName : Std.HashMap Name ConstantInfo) (roots : Array Name) : Std.HashSet Name := Id.run do
  let mut done : Std.HashSet Name := {}
  let mut todo := roots
  while !todo.isEmpty do
    let n := todo.back!
    todo := todo.pop
    if done.contains n then continue
    done := done.insert n
    let some c := byName[n]? | continue
    let next := c.type.getUsedConstants ++ match c with
      | .inductInfo v => v.ctors.toArray ++ v.all.toArray
      | .ctorInfo v => #[v.induct]
      | _ => #[]
    for m in next do
      if byName.contains m && !done.contains m then
        todo := todo.push m
  return done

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
  | "sig-consts" => do
    -- the private declarations whose constant the `.ir.sig` that `leanir` wrote holds: each must be
    -- one whose IR it exports (`isDeclPublic`, or `meta`), which importers inline and so name, one that
    -- its exported LCNF code names (an inductive type it matches on, say), or one that the types of
    -- these name, as the writer closes them (`leanir`'s `mkIRSigData`)
    let h ← IO.FS.Handle.mk out .write
    unless realSig do
      h.putStrLn "checked 0"
      return true
    let data ← readModuleDataParts sig
    let some (sigData, _) := data[0]? | return false
    let mut roots : Array Name := #[]
    for (ext, es) in sigData.entries do
      if ext == IR.declMapExt.name then
        roots := es.foldl (fun rs e => rs.push (unsafeCast e : IR.Decl).name) roots
      if ext == LCNF.baseExt.name || ext == LCNF.monoExt.name then
        let refs := es.foldl (fun s e => lcnfConsts (unsafeCast e : LCNF.Decl .pure) s) {}
        roots := roots ++ refs.toArray
    let byName : Std.HashMap Name ConstantInfo := sigData.constants.foldl (fun m c => m.insert c.name c) {}
    let allowed := closeConsts byName roots
    let priv := sigData.constants.filter (isPrivateName ·.name)
    h.putStrLn s!"checked {priv.size}"
    for c in priv do
      unless allowed.contains c.name do
        h.putStrLn s!"leaked {c.name}"
    return true
  | _ => do IO.eprintln s!"unknown kind '{kind}'"; return false

/-- Reads the dumps to write from `jobs`, one `KIND PREFIX OUT` per line. -/
unsafe def mainUnsafe (args : List String) : IO UInt32 := do
  let [jobs] := args | IO.eprintln "usage: IrDump JOBS"; return 2
  initSearchPath (← findSysroot)
  let env ← mkEmptyEnvironment
  let mut ok := true
  for line in (← IO.FS.lines jobs) do
    let [kind, pfx, out] := line.splitOn " " | continue
    unless ← dumpOne env kind pfx out do
      IO.eprintln s!"IrDump {kind} {pfx} failed"
      ok := false
  return if ok then 0 else 1

def main (args : List String) : IO UInt32 :=
  unsafe mainUnsafe args
