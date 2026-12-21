import Lean

/-!
Usage recording leaves each command's heartbeats as they are (LINUX-2693's heartbeat-equality case, LINUX-4034's
c-heartbeats). Each file of `files` is compiled with `LEAN_HEARTBEAT_REPORT=1` and `-DElab.async=false`, three times
with usage recording off and three times with it on (`--usage`). For every command whose `.hbreport` row is the same
in each side's three compiles, the two sides' rows must be the same. Each of these files had commands that
made more or fewer heartbeats with recording on while the recorders allocated on the compile's own heap and kept
references to its objects.

The plant: with `LEAN_USAGE_HB_PLANT=1`, every recorded read allocates one counted object more. At least one command
that is the same in the three compiles without recording must then differ, so this comparison can fail.
-/

open Lean

/-- Elab tests whose commands shifted with recording on, and whose commands are each the same in repeated compiles. -/
def files : List String :=
  ["simpAutoUnfold.lean", "unfoldr.lean", "simpSInt.lean", "instantiateMVarsShadow.lean", "moduleUsageResolved.lean"]

/-- The `.hbreport` rows of one compile of `file`, by `line:column name`: the heartbeats used at its tightest check. -/
def rows (file : String) (usage plant : Bool) : IO (Std.HashMap String Nat) := IO.FS.withTempDir fun dir => do
  let args := #["--root=..", "-DprintMessageEndPos=true", "-Dlinter.all=false", "-DElab.inServer=true",
    "-Dcompiler.postponeCompile=false", "-DElab.async=false", "-o", (dir / "M.olean").toString] ++
    (if usage then #[s!"--usage={dir / "M.usage"}"] else #[]) ++ #[file]
  let env := #[("LEAN_HEARTBEAT_REPORT", some "1"), ("LEAN_USAGE_HB_PLANT", if plant then some "1" else none)]
  let out ← IO.Process.output { cmd := "lean", args, env }
  unless out.exitCode == 0 do
    throw <| IO.userError s!"lean {file} failed ({out.exitCode}):\n{out.stdout}\n{out.stderr}"
  let lines := (← IO.FS.readFile (dir / "M.hbreport")).splitOn "\n" |>.filter (· != "")
  return lines.tail!.foldl (init := {}) fun m l =>
    match l.splitOn "\t" with
    | [pos, name, used, _, _] => m.insert s!"{pos} {name}" used.toNat!
    | _ => m

/-- The rows that are the same in each of `runs`, with their value. -/
def stable (runs : List (Std.HashMap String Nat)) : Std.HashMap String Nat :=
  match runs with
  | [] => {}
  | r :: rs => r.fold (init := {}) fun m k v => if rs.all (·[k]? == some v) then m.insert k v else m

#eval show IO Unit from do
  let mut differ : Array String := #[]
  let mut planted := 0
  let mut compared := 0
  for file in files do
    let off ← (List.range 3).mapM fun _ => rows file false false
    let on ← (List.range 3).mapM fun _ => rows file true false
    let plant ← rows file true true
    let off := stable off
    let on := stable on
    for (k, v) in off.toList do
      if let some w := on[k]? then
        compared := compared + 1
        if w != v then differ := differ.push s!"{file} {k}: {v} off, {w} on"
      if plant[k]? != some v then planted := planted + 1
  IO.println s!"commands compared: {decide (compared ≥ 40)}"
  IO.println s!"commands whose heartbeats differ with recording on: {differ}"
  IO.println s!"the plant changes a command's heartbeats: {decide (planted > 0)}"
