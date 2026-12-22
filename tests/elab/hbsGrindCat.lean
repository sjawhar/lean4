import Lean

/-! HbShifts' scratch measurement (not for push): `grind_cat.lean` compiled twelve times with usage recording off and
twelve times with it on (`-DElab.async=false`, `LEAN_HEARTBEAT_REPORT=1`, eight compiles at a time). For each report row
at 406:0, the values a side, the budgets it reported, and c-heartbeats' judgement (exact: both sides constant and equal;
noisy: |median on - median off| at most max(2 x range off, 1)). -/

open Lean

def rows (usage : Bool) : IO (Std.HashMap String (Nat × Nat × Nat)) := IO.FS.withTempDir fun dir => do
  let args := #["--root=..", "-DprintMessageEndPos=true", "-Dlinter.all=false", "-DElab.inServer=true",
    "-Dcompiler.postponeCompile=false", "-DElab.async=false", "-o", (dir / "M.olean").toString] ++
    (if usage then #[s!"--usage={dir / "M.usage"}"] else #[]) ++ #["grind_cat.lean"]
  let out ← IO.Process.output { cmd := "lean", args, env := #[("LEAN_HEARTBEAT_REPORT", some "1")] }
  unless out.exitCode == 0 do throw <| IO.userError s!"lean failed ({out.exitCode}):\n{out.stdout}\n{out.stderr}"
  let lines := (← IO.FS.readFile (dir / "M.hbreport")).splitOn "\n" |>.filter (· != "")
  return lines.tail!.foldl (init := {}) fun m l =>
    match l.splitOn "\t" with
    | [pos, name, used, max, thrown] => m.insert s!"{pos} {name}" (used.toNat!, max.toNat!, thrown.toNat!)
    | _ => m

def twiceMedian (xs : List Nat) : Int :=
  let s := xs.toArray.qsort (fun a b => decide (a < b))
  let n := s.size
  if n % 2 == 0 then ((s[n / 2 - 1]! + s[n / 2]! : Nat) : Int) else 2 * (s[n / 2]! : Int)

#eval show IO Unit from do
  let jobs := (List.range 12).flatMap fun _ => [false, true]
  let mut res : Array (Bool × Std.HashMap String (Nat × Nat × Nat)) := #[]
  let batches := [0, 8, 16].map fun s => (jobs.drop s).take 8
  for batch in batches do
    let ts ← batch.mapM fun u => IO.asTask (prio := .dedicated) (do return (u, ← rows u))
    for t in ts do res := res.push (← IO.ofExcept t.get)
  let keys := (res.foldl (init := (∅ : Std.HashSet String)) fun s (_, m) =>
    m.fold (init := s) fun s k _ => if k.startsWith "406:0 " then s.insert k else s).toList
  for k in keys do
    let side (u : Bool) := res.toList.filterMap fun (v, m) => if v == u then m[k]? else none
    let (off, on) := (side false, side true)
    let budgets := (off ++ on).map (·.2.1) |>.eraseDups
    let xs := off.map (·.1)
    let ys := on.map (·.1)
    let exact := xs.all (· == xs.head!) && ys.all (· == ys.head!)
    let spread := xs.foldl max 0 - xs.foldl min xs.head!
    let ok := if exact then xs.head! == ys.head! && budgets.length == 1
      else budgets.length == 1 && (twiceMedian ys - twiceMedian xs).natAbs ≤ 2 * max (2 * spread) 1
    IO.println s!"ROW {k}: rows off {off.length}, on {on.length}; budgets {budgets}; off {xs}; on {ys}; \
      {if exact then "exact" else "noisy"}; passes: {ok}"
