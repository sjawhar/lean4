import Lean.Util.ModuleUsage.Writer
import Lean.Util.UsageSlices
import Lean.Util.ModuleUsage.Kinds.Extra
/-! The accessor census of the question-traces plan (R6): every call of a usage recorder in `src/Lean` (and the
githash reader of `src/Init/Meta/Defs.lean`) carries, on the line directly above it, the selectors of the accessor it
records for, as `-- usage selector: <name>, ...`, and the trace writer asks that recorder's reads through each of them
(`Lean.ModuleUsage.selectorsOf`). The census lists every call site with its selectors, so a call without an annotation,
an annotation another selector, or a selector the writer does not ask changes its output. Comments, docstrings and
string literals are not call sites, nor are the recorders' own definitions. -/
open Lean ModuleUsage

/-- Each recorder, with the kinds of read it records (`Lean.AttributedRead.kind`): `noteFoundIn`, `noteResolvedIn` and
`noteSigIn` record the kind of the view they are given, or their unknown-view kind. -/
def recorders : Array (String × Array UInt8) := #[
  ("noteFound", #[1]), ("noteFoundIn", #[18, 19, 1]), ("noteFoundPrivate", #[19]), ("noteFoundProvider", #[20]),
  ("noteResolved", #[2]), ("noteResolvedIn", #[21, 22, 2]), ("noteUsageDecl", #[3]), ("noteUsageModule", #[4]),
  ("noteUsageScope", #[5]), ("noteUsageState", #[6]), ("noteUsageInstance", #[7]), ("noteUsageHeaders", #[8]),
  ("noteFoundAll", #[10]), ("noteAllResolved", #[11]), ("noteModuleMember", #[12]), ("noteModuleList", #[13]),
  ("noteModuleIdx", #[14]), ("noteModuleOrder", #[15]), ("noteToolchainInfo", #[16]), ("getGithash", #[16]),
  ("noteModulesUnderAnyRuntimeIR", #[17]), ("noteImportAllModules", #[23]), ("noteSigIn", #[33, 34, 35]),
  ("noteSigPrivate", #[34]), ("noteSigProvider", #[36]), ("noteBodyRead", #[9])]

def isIdentChar (c : Char) : Bool := c.isAlphanum || c == '_' || c == '.' || c == '\'' || c == '?' || c == '!'

/-- The code of `line`, with string literals blanked, the part of a block comment it holds removed, and the rest from
`--` dropped; `depth` is the block-comment nesting at its start and at its end. -/
def codeOf (line : String) (depth : Nat) : String × Nat := Id.run do
  let cs := line.toList.toArray
  let mut out := ""
  let mut d := depth
  let mut i := 0
  let mut inStr := false
  while i < cs.size do
    let c := cs[i]!
    let n := cs[i + 1]?.getD ' '
    if d > 0 then
      if c == '/' && n == '-' then d := d + 1; i := i + 2
      else if c == '-' && n == '/' then d := d - 1; i := i + 2
      else i := i + 1
    else if inStr then
      if c == '\\' then i := i + 2
      else
        if c == '"' then inStr := false
        i := i + 1
    else if c == '"' then inStr := true; out := out.push ' '; i := i + 1
    else if c == '-' && n == '-' then break
    else if c == '/' && n == '-' then d := d + 1; i := i + 2
    else out := out.push c; i := i + 1
  return (out, d)

/-- The identifiers of `code`. -/
def identsOf (code : String) : Array String := Id.run do
  let mut out := #[]
  let mut cur := ""
  for c in code.toList do
    if isIdentChar c then cur := cur.push c
    else
      unless cur.isEmpty do out := out.push cur
      cur := ""
  unless cur.isEmpty do out := out.push cur
  return out

/-- The selectors the writer asks reads of the kinds `ks` through. -/
def selectorNames (ks : Array UInt8) : Array String := ks.flatMap fun k => (selectorsOf k).map (·.label)

/-- Recorders of no attributed read, each with the selectors the writer asks its questions through: the extra use
cause recorder, whose `extra` questions the writer asks through `extraSelector`. -/
def otherRecorders : Array (String × Array String) := #[("noteExtraModUseCause", #[extraSelector.label])]

/-- The recorder `ident` calls, if it names one: the recorder's own name, or a name ending in `.` and it, with the
selectors the writer asks its reads through. -/
def recorderOf? (ident : String) : Option (String × Array String) :=
  let named (r : String) := ident == r || ident.endsWith ("." ++ r)
  match recorders.find? (named ·.1) with
  | some (r, ks) => some (r, selectorNames ks)
  | none => otherRecorders.find? (named ·.1)

/-- The selectors of an annotation line, if it is one. -/
def annotation? (line : String) : Option (Array String) := do
  let t := line.trimAscii.toString
  let pfx := "-- usage selector: "
  guard (t.startsWith pfx)
  return ((t.drop pfx.length).toString.splitOn ",").toArray.map (·.trimAscii.toString)

/-- The recorders each slice of the plan adds beyond the base (C3's slice manifest), by slice. S1 adds none: the
recorders above are its base. A slice that changes `lean` adds its recorders to `recorders` (or `otherRecorders`), its
row here, and its `builtin_initialize registerUsageSlice` line. -/
def sliceRecorders : Array (Name × Array String) :=
  #[(`S5h, #["noteSigIn", "noteSigPrivate", "noteSigProvider", "noteBodyRead"]), (`S5k, #["noteExtraModUseCause"])]

/-- The registry's issues: a registered slice with no row in `table`, a registered slice one of whose recorders has no
call site in the source (`called`), and an unregistered slice one of whose recorders has one. -/
def sliceIssues (registered : Array Name) (table : Array (Name × Array String)) (called : Array String) :
    Array String := Id.run do
  let mut out := #[]
  for s in registered do
    if !table.any (·.1 == s) then out := out.push s!"registered slice {s} has no row"
  for (s, rs) in table do
    for r in rs do
      if registered.contains s && !called.contains r then
        out := out.push s!"registered slice {s}: no call site of its recorder {r}"
      if !registered.contains s && called.contains r then
        out := out.push s!"unregistered slice {s}: its recorder {r} has a call site"
  return out

partial def leanFiles (dir : System.FilePath) : IO (Array System.FilePath) := do
  let mut out := #[]
  for e in (← dir.readDir).qsort (·.fileName < ·.fileName) do
    if (← e.path.isDir) then out := out ++ (← leanFiles e.path)
    else if e.path.extension == some "lean" then out := out.push e.path
  return out

#eval show IO Unit from do
  let root : System.FilePath := ".." / ".." / "src"
  unless (← (root / "Lean").isDir) do
    IO.println s!"UNKNOWN: no directory {root / "Lean"} from {← IO.currentDir}"
    return
  let files := (← leanFiles (root / "Lean")) ++ #[root / "Init" / "Meta" / "Defs.lean"]
  let mut sites := 0
  let mut unannotated : Array String := #[]
  let mut unasked : Array String := #[]
  let mut called : Array String := #[]
  for f in files do
    let rel := (f.toString.drop (root.toString.length + 1)).toString
    let lines := (← IO.FS.readFile f).splitOn "\n" |>.toArray
    let mut depth := 0
    let mut rows : Array String := #[]
    for i in [0:lines.size] do
      let (code, d) := codeOf lines[i]! depth
      depth := d
      let ids := identsOf code
      -- a recorder's own definition (`def noteFound`, its `...Native` variant) is no call site
      if ids.contains "def" || ids.contains "opaque" || ids.contains "abbrev" then continue
      for id in ids do
        let some (r, writerSels) := recorderOf? id | continue
        sites := sites + 1
        unless called.contains r do called := called.push r
        match (if i == 0 then none else annotation? lines[i - 1]!) with
        | none => unannotated := unannotated.push s!"{rel}: {r}: {lines[i]!.trimAscii}"
        | some sels =>
          rows := rows.push s!"  {r} [{", ".intercalate sels.toList}]"
          for s in sels do
            unless writerSels.contains s do unasked := unasked.push s!"{rel}: {r} through {s}"
    unless rows.isEmpty do
      IO.println rel
      for r in rows do IO.println r
  IO.println s!"files read: over 1000: {decide (files.size > 1000)}, call sites: {sites}"
  IO.println s!"unannotated: {unannotated.size}"
  for u in unannotated do IO.println s!"  {u}"
  IO.println s!"selectors the writer does not ask: {unasked.size}"
  for u in unasked do IO.println s!"  {u}"
  -- C3's slice manifest, read from this binary's own registry (never a hand list)
  let registered ← usageSlices
  IO.println s!"registered slices: {← usageSlicesJson}"
  let issues := sliceIssues registered sliceRecorders called
  IO.println s!"slice registry issues: {issues.size}"
  for u in issues do IO.println s!"  {u}"
  -- controls: a test-only registration whose recorder has no call site, and a recorder of an unregistered slice that
  -- has call sites (`noteFound`), must each be an issue
  registerUsageSlice `S1TestOnly
  let withTest ← usageSlices
  let absent := sliceIssues withTest (sliceRecorders.push (`S1TestOnly, #["noteS1TestOnlyRecorder"])) called
  IO.println s!"control: a registration whose recorder sites are absent is an issue: {absent.size == issues.size + 1}"
  let some calledOne := called[0]? | IO.println "UNKNOWN: no recorder has a call site"; return
  let unregistered := sliceIssues registered (sliceRecorders.push (`S1TestUnregistered, #[calledOne])) called
  IO.println s!"control: an unregistered slice's recorder with call sites is an issue: {unregistered.size == issues.size + 1}"
