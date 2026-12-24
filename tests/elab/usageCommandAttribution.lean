import Lean.Util.ModuleUsage.Trace
/-! The command a read is attributed to (`Lean.usageCommand`) when the command reaches it through another path: a task
runs under the command that made it, whichever thread runs it (a `sync` continuation runs on the thread that resolves
its source); a later command that is served from a cache that an earlier command filled (the persistent type-class
resolution cache, the realization memo of `Environment.realizeValue`) asks what the computation that filled it asked;
and the questions of the process-wide recorders (the names the interpreter runs, the specialization cache's keys) go
to the command that made them. Command reuse checks only the questions of the command it reuses. -/
open Lean ModuleUsage

#eval show IO Unit from do
  enableUsageRecording
  enableUsageReads
  let prev ← usageCommand
  let p ← IO.Promise.new (α := Unit)
  usageSetCommand 7
  let t ← BaseIO.mapTask (sync := true) (t := p.result?) fun _ => pure (noteFound `Nat.succ ())
  usageSetCommand 9
  p.resolve ()
  let _ ← IO.wait t
  usageSetCommand 11
  let t2 ← IO.asTask (prio := .dedicated) (pure (noteFound `Nat.pred ()))
  usageSetCommand prev
  let _ ← IO.wait t2
  let reads ← attributedReads
  let under (n : Name) : List UInt64 := (reads.filter (·.a == n) |>.map (·.cmd)).toList.eraseDups
  IO.println s!"Nat.succ, read by a sync continuation made under 7 and resolved under 9, is read under {under `Nat.succ}"
  IO.println s!"Nat.pred, read by a dedicated task made under 11, is read under {under `Nat.pred}"

def libSrc : String := "import Lean
structure A.T where n : Nat
instance A.instT : Inhabited A.T := ⟨⟨0⟩⟩
def A.f : Nat → Nat
  | 0 => 0
  | n + 1 => A.f n
@[noinline] def A.h (n : Nat) : Nat := n + 1
def A.g (n : Nat) : Nat := A.h n
def A.k : Nat := 3
"

def mainSrc : String := "import A
open Lean Elab Command
set_option trace.Meta.synthInstance.cache true in
def x1 : Inhabited A.T := inferInstance
set_option trace.Meta.synthInstance.cache true in
def x2 : Inhabited A.T := inferInstance
theorem e1 : A.f 0 = 0 := by simp [A.f]
theorem e2 : A.f 0 = 0 := by simp [A.f]
#eval A.g 1
def y5 (l : List Nat) : List Nat := l.map A.g
run_cmd do let c ← usageCommand; usageSetCommand 0; discard <| getConstInfo ``A.k; usageSetCommand c
"

def require (ok : Bool) (msg : String) : IO Unit := unless ok do throw (IO.userError msg)

def compile (dir : System.FilePath) (mod : String) (extra : Array String) : IO String := do
  let inherited := (← IO.getEnv "LEAN_PATH").getD ""
  let path := System.SearchPath.toString ([dir] ++ System.SearchPath.parse inherited)
  let out ← IO.Process.output {
    cmd := "lean", cwd := dir, env := #[("LEAN_PATH", some path)]
    args := #[s!"--root={dir}", "-o", s!"{mod}.olean"] ++ extra ++ #[s!"{mod}.lean"] }
  require (out.exitCode == 0) s!"lean {mod} failed ({out.exitCode}):\n{out.stdout}\n{out.stderr}"
  return out.stdout

/-- Whether `q` names a declaration of `A` or the class `Inhabited`. -/
def ofInterest (q : Question) : Bool :=
  q.names.any fun n => n.getRoot == `A || n == ``Inhabited

#eval show IO Unit from IO.FS.withTempDir fun dir => do
  IO.FS.writeFile (dir / "A.lean") libSrc
  discard <| compile dir "A" #[]
  IO.FS.writeFile (dir / "B.lean") mainSrc
  let out ← compile dir "B" #["--qtrace=B.qtrace", s!"--qtrace-identity={String.mk (List.replicate 64 '0')}"]
  let t ← IO.ofExcept <| Trace.decode? (← IO.FS.readBinFile (dir / "B.qtrace"))
  -- the commands after `open`, from 0
  let all (i : Nat) : Array Question := t.commands[i + 1]!.questions.map (t.questions[·]!.1)
  let cmd (i : Nat) : Array Question := (all i).filter ofInterest
  let asks (i : Nat) (p : Question → Bool) : Bool := (all i).any p
  IO.println s!"command 0 asks the instances of Inhabited: {asks 0 fun q => q.kind == .inst && ofInterest q}"
  IO.println s!"command 1 is served from the type-class cache: {(out.splitOn "cached: Inhabited A.T").length == 2}"
  IO.println s!"command 1 asks what command 0 asks: {cmd 1 == cmd 0}"
  IO.println s!"command 2 asks about A.f: {asks 2 fun q => q.names.contains `A.f}"
  IO.println s!"command 3, served from the realization memo that command 2 filled, asks what command 2 asks: \
    {cmd 3 == cmd 2}"
  IO.println s!"command 4 asks for the meaning of A.h, which the interpreter runs for A.g: \
    {asks 4 fun q => q.kind == .const && q.names == #[`A.h] && q.field == .semantic}"
  IO.println s!"command 5 asks about a specialization: {asks 5 fun q => q.kind == .spec}"
  let unattributedK := t.unattributed.any fun i => (t.questions[i]!.1).names == #[`A.k]
  IO.println s!"attributionComplete: {t.attributionComplete}; an unattributed question about A.k: {unattributedK}"
