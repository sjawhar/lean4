import Lean
/-! The `.bodyreads` sidecar: `lean --usage=B.usage` writes `B.bodyreads`, which lists under `A` the imported
definition `f`, whose value the kernel unfolds to check `f = 2 := rfl`, with the digest that `A.usage` records for `f`
in `own`. It does not list `g`, which the kernel compares with itself without unfolding it, nor `h`, which `B` declares
and whose value the kernel also unfolds. -/
open Lean ModuleUsage

def compile (dir : System.FilePath) (m src : String) : IO Unit := do
  IO.FS.writeFile (dir / s!"{m}.lean") src
  let inherited := (← IO.getEnv "LEAN_PATH").getD ""
  let path := System.SearchPath.toString ([dir] ++ System.SearchPath.parse inherited)
  let out ← IO.Process.output {
    cmd := "lean"
    args := #[s!"--root={dir}", "-o", s!"{m}.olean", s!"--usage={m}.usage", s!"{m}.lean"]
    cwd := dir
    env := #[("LEAN_PATH", some path)] }
  unless out.exitCode = 0 do
    throw <| IO.userError s!"lean {m} failed ({out.exitCode}):\n{out.stdout}\n{out.stderr}"

/-- The digest `rows` (`[name, digest]` pairs) holds for `n`. -/
def digestFor? (rows : Array Json) (n : Name) : Option Json :=
  rows.findSome? fun | .arr #[k, d] => if k == nameToJson n then some d else none | _ => none

#eval show IO Unit from IO.FS.withTempDir fun dir => do
  compile dir "A" "def f : Nat := 2\ndef g : Nat := 3\n"
  compile dir "B" "import A\ntheorem e : f = 2 := rfl\ntheorem u : g = g := rfl\ndef h : Nat := 4\n\
    theorem k : h = 4 := rfl\n"
  let j ← IO.ofExcept <| Json.parse (← IO.FS.readFile (dir / "B.bodyreads"))
  IO.println s!"complete {j.getObjValAs? Bool "complete" |>.toOption} version {j.getObjValAs? Nat "version" |>.toOption}"
  let groups ← IO.ofExcept <| j.getObjValAs? (Array Json) "bodyReads"
  let some rows := groups.findSome? (fun | .arr #[m, .arr rs] => if m == nameToJson `A then some rs else none | _ => none)
    | throw (IO.userError s!"B.bodyreads has no group for A: {j.compress}")
  let listed := [`f, `g, `h].filter fun n => (digestFor? rows n).isSome
  IO.println s!"listed under A: {listed} of {rows.size}"
  let ownGroup := groups.any fun | .arr #[m, _] => m == nameToJson `B | _ => false
  IO.println s!"group for B itself: {ownGroup}"
  let a ← IO.ofExcept <| Json.parse (← IO.FS.readFile (dir / "A.usage"))
  let own ← IO.ofExcept <| a.getObjValAs? (Array Json) "own"
  IO.println s!"f's digest is A.usage's own: {(digestFor? rows `f).isSome && digestFor? rows `f == digestFor? own `f}"
