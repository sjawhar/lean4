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

The second half refuses the recorder heap's reservation (the test-only `LEAN_USAGE_HEAP_RESERVE_TEST`, with a size the
kernel refuses) with recording on: no recorder runs, so every command that is the same in three compiles each way is
the same as with recording off and the reservation refused alike (without the reservation the compile's heap gets
another address space, which moves address-sensitive commands such as `simprocEval3.lean` 23:0 by itself). Its plant,
the test-only `LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST=1`, keeps the recorders running in the compile's arenas after the
refusal, the behaviour before the fix, and must change a command: the probe's `hbprobe.control.base` counts one
heartbeat more whenever recording is on.
-/

open Lean

/-- Elab tests whose commands shifted with recording on, and whose commands are each the same in repeated compiles. -/
def files : List String :=
  ["simpAutoUnfold.lean", "unfoldr.lean", "simpSInt.lean", "instantiateMVarsShadow.lean", "moduleUsageResolved.lean"]

/-- The `.hbreport` rows of one compile of `file`, by `line:column name`: the heartbeats used at its tightest check;
`env` adds environment variables. -/
def rows (file : String) (usage : Bool) (env : Array (String × Option String) := #[]) :
    IO (Std.HashMap String Nat) := IO.FS.withTempDir fun dir => do
  let args := #["--root=..", "-DprintMessageEndPos=true", "-Dlinter.all=false", "-DElab.inServer=true",
    "-Dcompiler.postponeCompile=false", "-DElab.async=false", "-o", (dir / "M.olean").toString] ++
    (if usage then #[s!"--usage={dir / "M.usage"}"] else #[]) ++ #[file]
  let out ← IO.Process.output { cmd := "lean", args, env := #[("LEAN_HEARTBEAT_REPORT", some "1")] ++ env }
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
    let off ← (List.range 3).mapM fun _ => rows file false
    let on ← (List.range 3).mapM fun _ => rows file true
    let plant ← rows file true #[("LEAN_USAGE_HB_PLANT", some "1")]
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

/-- For the refused reservation: a file whose commands moved while the recorders ran in the compile's arenas, and the
probe, whose `hbprobe.control.base` counts one heartbeat more whenever recording is on. -/
def refusedFiles : List String := ["simprocEval3.lean", "heartbeatReportProbe.lean"]

#eval show IO Unit from do
  let refuse := ("LEAN_USAGE_HEAP_RESERVE_TEST", some "4611686018427387904")
  let fallbackOn := ("LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST", some "1")
  let mut differ : Array String := #[]
  let mut offDiffer : Array String := #[]
  let mut moved := 0
  for file in refusedFiles do
    -- recording off with the reservation refused too, which changes nothing there but the address space the
    -- compile's heap gets: both sides then have the same, and a difference can come only from the recorders
    let off := stable (← (List.range 3).mapM fun _ => rows file false #[refuse])
    let refused := stable (← (List.range 3).mapM fun _ => rows file true #[refuse])
    -- the fallback acts only where recording is on: with it off, the switch changes nothing
    let offFallback := stable (← (List.range 3).mapM fun _ => rows file false #[refuse, fallbackOn])
    let fallback ← rows file true #[refuse, fallbackOn]
    for (k, v) in off.toList do
      if let some w := refused[k]? then
        if w != v then differ := differ.push s!"{file} {k}: {v} off, {w} refused"
      if let some w := offFallback[k]? then
        if w != v then offDiffer := offDiffer.push s!"{file} {k}: {v} off, {w} off with the fallback"
      if fallback[k]? != some v then moved := moved + 1
  IO.println s!"commands whose heartbeats differ with the reservation refused: {differ}"
  IO.println s!"commands whose heartbeats the fallback changes with recording off: {offDiffer}"
  IO.println s!"the fallback in the compile's arenas changes a command's heartbeats: {decide (moved > 0)}"

/-- For the compile-heap switch (`LEAN_USAGE_HEAP_COMPILE_HEAP_TEST=1`, tests only): a file of simp's reads, and the
probe, whose read commands it must change. -/
def compileHeapFiles : List String := ["simpSInt.lean", "heartbeatReportProbe.lean"]

#eval show IO Unit from do
  let sw := ("LEAN_USAGE_HEAP_COMPILE_HEAP_TEST", some "1")
  let mut moved := 0
  let mut probes := 0
  for file in compileHeapFiles do
    -- the switch on both sides: with recording off it changes nothing, so a difference comes from the recorders
    let off := stable (← (List.range 3).mapM fun _ => rows file false #[sw])
    let on := stable (← (List.range 3).mapM fun _ => rows file true #[sw])
    for (k, v) in off.toList do
      if let some w := on[k]? then
        let name := (k.splitOn " ").getLast!
        if w != v && !name.startsWith "hbprobe.control" then
          moved := moved + 1
          if name.startsWith "hbprobe." then probes := probes + 1
  IO.println s!"the compile-heap switch changes commands' heartbeats: {decide (moved ≥ 10)}"
  IO.println s!"the compile-heap switch changes a probe's heartbeats: {decide (probes > 0)}"
