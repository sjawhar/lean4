import Lean.Util.ModuleUsage.Contrib
/-! Per-command attribution in the `.qtrace` record (task 1.2 of the question-traces plan): `lean --qtrace` on a
module whose commands each read a different name of an imported module lists each name's questions under the command
that read it, including a theorem whose proof elaborates asynchronously (`Elab.async`, on for a compile) and the read
that a linter registered by the imported module makes in each command's asynchronous linter task, and no question
without a command. A local declaration's docstring read by one command, replaced by a later command
(`addDocStringCore`) and read again shows two different local answers, under the two reading commands. The imported
module's own compile writes its `.qcontrib` (one `plain` view holding its constants) and its `.qtimes`.

Each constant lookup is asked through the view it went through (R6): in a `module` file, a public signature's lookup
goes through the public base (`publicConst`) and a private body's through the private base (`privateConst`), never
both; in a non-module file every lookup goes through the private base.

A local answer is computed over the commands before the asking one (C1 R4): a later command that changes what the
module's outputs say of a local declaration (an `attribute [irreducible]`, which its exact row covers) leaves an
earlier command's local answers as they are. -/
open Lean ModuleUsage

def libSrc : String := "import Lean
open Lean Elab Command
def A.one : Nat := 1
def A.two : Nat := 2
theorem A.three : A.one + A.two = 3 := rfl
def A.four : Nat := 4
initialize addLinter { name := `A.readsFour, run := fun _ => discard <| getConstInfo ``A.four }
"

def mainSrc : String := "import Lean
import A
open Lean Elab Command
def b1 : Nat := A.one
def b2 : Nat := A.two
theorem b3 : A.one + A.two = 3 := by exact A.three
/-- first -/ def loc : Nat := 0
run_cmd do logInfo m!\"{(← findDocString? (← getEnv) ``loc).getD \"\"}\"
run_cmd addDocStringCore ``loc \"second\"
run_cmd do logInfo m!\"{(← findDocString? (← getEnv) ``loc).getD \"\"}\"
"

def modLibSrc : String := "module
public def C.pub : Nat := 1
public def C.hid : Nat := 2
"

def modMainSrc : String := "module
public import C
public def d1 (_ : Fin C.pub) : Nat := 0
def d2 : Nat := C.hid
"

def require (ok : Bool) (msg : String) : IO Unit := unless ok do throw (IO.userError msg)

def compile (dir : System.FilePath) (mod : String) (extra : Array String) : IO Unit := do
  let inherited := (← IO.getEnv "LEAN_PATH").getD ""
  let path := System.SearchPath.toString ([dir] ++ System.SearchPath.parse inherited)
  let out ← IO.Process.output {
    cmd := "lean", cwd := dir, env := #[("LEAN_PATH", some path)]
    args := #[s!"--root={dir}", "-o", s!"{mod}.olean"] ++ extra ++ #[s!"{mod}.lean"] }
  require (out.exitCode == 0) s!"lean {mod} failed ({out.exitCode}):\n{out.stdout}\n{out.stderr}"

/-- Whether `q` names a declaration of `A`, `C` or the local `loc`: the reads the commands above make on purpose. -/
def ofInterest (q : Question) : Bool :=
  q.names.any fun n => n.getRoot == `A || n.getRoot == `C || n == `loc

#eval show IO Unit from IO.FS.withTempDir fun dir => do
  IO.FS.writeFile (dir / "A.lean") libSrc
  compile dir "A" #["--qcontrib=A.qcontrib", "--qtimes=A.qtimes"]
  -- the contribution record of `A`, a non-module file: one view, `plain`, holding A's constants
  let c ← IO.ofExcept <| Contrib.decode? (← IO.FS.readBinFile (dir / "A.qcontrib"))
  IO.println s!"A.qcontrib: views {c.moduleDigest.map (·.1.label)}, complete {c.complete}, \
    A.four in plain: {(c.item? .plain false { kind := .const, names := #[`A.four], field := .semantic }).isSome}"
  let times := (← IO.FS.readFile (dir / "A.qtimes")).splitOn "\n" |>.filter (!·.isEmpty)
  IO.println s!"A.qtimes: a line per command: {decide (times.length ≥ 6)}"
  IO.FS.writeFile (dir / "B.lean") mainSrc
  compile dir "B" #["--qtrace=B.qtrace", s!"--qtrace-identity={String.mk (List.replicate 64 '0')}"]
  let t ← IO.ofExcept <| Trace.decode? (← IO.FS.readBinFile (dir / "B.qtrace"))
  let src := mainSrc.toUTF8
  -- each distinct local answer of a question of interest, numbered in order of first appearance
  let mut locals : Array Digest := #[]
  for c in t.commands do
    let line := (String.fromUTF8! (src.extract c.startPos c.stopPos)).splitOn "\n" |>.head!
    IO.println s!"command {c.idx}: {line}"
    for i in c.questions do
      let (q, _) := t.questions[i]!
      unless ofInterest q do continue
      let mut row := s!"  {q}"
      if let some (_, d) := c.localAnswers.find? (·.1 == i) then
        unless locals.contains d do locals := locals.push d
        row := row ++ s!" (local answer L{locals.idxOf d + 1})"
      IO.println row
  IO.println s!"unattributed questions: {t.unattributed.size}"
  for i in t.unattributed[:5] do
    IO.println s!"  {t.questions[i]!.1}"
  -- the module files: each lookup through the view it went through
  IO.FS.writeFile (dir / "C.lean") modLibSrc
  compile dir "C" #[]
  IO.FS.writeFile (dir / "D.lean") modMainSrc
  compile dir "D" #["--qtrace=D.qtrace", s!"--qtrace-identity={String.mk (List.replicate 64 '0')}"]
  let t ← IO.ofExcept <| Trace.decode? (← IO.FS.readBinFile (dir / "D.qtrace"))
  let src := modMainSrc.toUTF8
  for c in t.commands do
    let line := (String.fromUTF8! (src.extract c.startPos c.stopPos)).splitOn "\n" |>.head!
    IO.println s!"D command {c.idx}: {line}"
    for i in c.questions do
      let (q, _) := t.questions[i]!
      if ofInterest q && q.kind == .const then IO.println s!"  {q}"
  let through (n : Name) (s : Selector) : Bool :=
    t.questions.any fun (q, _) => q.kind == .const && q.names == #[n] && q.selector == s
  IO.println s!"C.hid (a private body's lookup) through publicConst: {through `C.hid .publicConst}; \
    C.pub (a public signature's lookup) through publicConst: {through `C.pub .publicConst}"

/-- A module whose second command reads the local `f`; with `later`, a third command makes `f` irreducible. -/
def fwdSrc (later : Bool) : String :=
  "def f : Nat := 1\ndef g : Nat := f\n" ++ if later then "attribute [irreducible] f\n" else ""

#eval show IO Unit from IO.FS.withTempDir fun dir => do
  let localAnswersOfG (sub : String) (later : Bool) : IO (Array (Question × Digest)) := do
    IO.FS.createDirAll (dir / sub)
    IO.FS.writeFile (dir / sub / "F.lean") (fwdSrc later)
    compile (dir / sub) "F" #["--qtrace=F.qtrace", s!"--qtrace-identity={String.mk (List.replicate 64 '0')}"]
    let t ← IO.ofExcept <| Trace.decode? (← IO.FS.readBinFile (dir / sub / "F.qtrace"))
    let g := t.commands[1]!
    return g.localAnswers.filterMap fun (i, d) =>
      let q := t.questions[i]!.1
      if q.kind == .const && q.names == #[`f] then some (q, d) else none
  let without ← localAnswersOfG "without" false
  let with_ ← localAnswersOfG "with" true
  IO.println s!"def g := f: local answers about f: {without.map (·.1)}; the same when a later command makes f \
    irreducible: {without == with_}"
