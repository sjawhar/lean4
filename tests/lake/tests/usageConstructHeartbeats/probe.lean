import Lean
/-!
The heartbeat probe of the construct markers (LINUX-4034): each fixed command below is elaborated through the
toolchain's own command and term elaborators (`elabCommand`), which mark the construct of each command and term for
the usage records (`Lean.noteConstructEnter`), and its heartbeats are printed. `test.sh` compares the counts with
those of the base toolchain, which has no markers.
-/
open Lean Elab Command

#eval show CommandElabM Unit from do
  let cmds ← [
    `(command| theorem probeSimp (n : Nat) (xs : List Nat) : (xs ++ []).length + n * 1 = n + xs.length := by simp; omega),
    `(command| def probeFold (xs : List Nat) : Nat := xs.foldl (fun acc x => acc + x * x) 0),
    `(command| theorem probeOmega (a b c : Nat) (h : a < b) (h' : b < c) : a + 2 ≤ c := by omega),
    `(command| instance : Inhabited (Nat × List String) := ⟨(0, ["probe"])⟩),
    `(command| example : (fun (x : Nat) => x + 0) = id := by funext x; simp)].mapM id
  for c in cmds do
    let h0 ← IO.getNumHeartbeats
    elabCommand c
    let h1 ← IO.getNumHeartbeats
    logInfo m!"heartbeats {h1 - h0}"
