import Lean
/-!
The heartbeat probe of usage recording (LINUX-4034): each fixed command below is elaborated through the toolchain's own
command and term elaborators (`elabCommand`), which mark the construct of each command and term for the usage records
(`Lean.noteConstructEnter`), and its heartbeats are printed; then the instrument's control. `probe.sh` compares the
counts with recording on and off under one toolchain (the gate), and `driver.sh` also with the release before (a
reported figure). With `HB_PROBE_CONTROL` set, the control allocates one counted object (`probe.sh` sets it for the
recording-on run alone, so that the comparison must see exactly +1 there); with `HB_PROBE_PLANT` set, each command
allocates one more, recording on or off (`driver.sh`'s HB_HEAD_PLANT).
-/
open Lean Elab Command

#eval show CommandElabM Unit from do
  let cmds ← [
    `(command| theorem probeSimp (n : Nat) (xs : List Nat) : (xs ++ []).length + n * 1 = n + xs.length := by simp; omega),
    `(command| def probeFold (xs : List Nat) : Nat := xs.foldl (fun acc x => acc + x * x) 0),
    `(command| theorem probeOmega (a b c : Nat) (h : a < b) (h' : b < c) : a + 2 ≤ c := by omega),
    `(command| instance : Inhabited (Nat × List String) := ⟨(0, ["probe"])⟩),
    `(command| example : (fun (x : Nat) => x + 0) = id := by funext x; simp)].mapM id
  let control := (← IO.getEnv "HB_PROBE_CONTROL").isSome
  let plant := (← IO.getEnv "HB_PROBE_PLANT").isSome
  for c in cmds do
    let h0 ← IO.getNumHeartbeats
    elabCommand c
    if plant then discard <| IO.mkRef (0 : Nat)
    let h1 ← IO.getNumHeartbeats
    logInfo m!"heartbeats {h1 - h0}"
  -- the control's allocation costs more the first time it runs; the second run is the figure
  let mut last := 0
  for _ in [0:2] do
    let h0 ← IO.getNumHeartbeats
    if control then discard <| IO.mkRef (0 : Nat)
    let h1 ← IO.getNumHeartbeats
    last := h1 - h0
  logInfo m!"control {last}"
