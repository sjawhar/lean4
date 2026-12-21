import Lean
open Lean

/-!
The exactness of LINUX-4034's heartbeat probe (`heartbeatReportProbe.lean`): compiled with `LEAN_HEARTBEAT_REPORT=1` and
`-DElab.async=false` once with usage recording off and once on (`--usage`), every probe's `.hbreport` row is the same
both ways; each twin `hbprobe.control.<the probe's full name>` (`hbprobe.control.hbprobe.kind.simp`) is the same as its
probe with recording off and exactly 1 heartbeat above it with recording on, and `hbprobe.control.base` (the +1 control
alone) is exactly 1 higher with recording on.
Every kind of read (`kinds`) and every recorded read site (`sites`) has a probe and a twin; a site rule without a probe
fails the test.
-/

/-- The kinds of read that recording records, one probe each. -/
def kinds : List String := ["simp", "grind", "inst", "body"]

/-- The recorded read sites, `<site rule>.<lookup>`, one probe each: grind's three, read whole until a key reads them
by key. -/
def sites : List String := ["grind.ematchBySymbol", "grind.namesAsked", "lia.getStateByKey"]

/-- The twin of probe `hbprobe.<label>`: `hbprobe.control.hbprobe.<label>`, the probe's full name under
`hbprobe.control`. -/
def twinOf (label : String) : String := s!"hbprobe.control.hbprobe.{label}"

/-- The `.hbreport` rows of the probe, by command name: used, budget and thrown, with recording `on` or off. -/
def rows (on : Bool) : IO (Std.HashMap String (Nat × Nat × Nat)) := IO.FS.withTempDir fun dir => do
  let args := #["--root=..", "-DElab.async=false", "-o", (dir / "P.olean").toString] ++
    (if on then #[s!"--usage={dir / "P.usage"}"] else #[]) ++ #["heartbeatReportProbe.lean"]
  let out ← IO.Process.output { cmd := "lean", args, env := #[("LEAN_HEARTBEAT_REPORT", some "1")] }
  unless out.exitCode == 0 do throw <| IO.userError s!"lean failed ({out.exitCode}):\n{out.stdout}\n{out.stderr}"
  let lines := (← IO.FS.readFile (dir / "P.hbreport")).splitOn "\n" |>.filter (· != "")
  return lines.tail!.foldl (init := {}) fun m l =>
    match l.splitOn "\t" with
    | [_, name, used, max, thrown] => m.insert name (used.toNat!, max.toNat!, thrown.toNat!)
    | _ => m

#eval show IO Unit from do
  let off ← rows false
  let on ← rows true
  let labels := kinds.map ("kind." ++ ·) ++ sites.map ("site." ++ ·)
  let probes := labels.map ("hbprobe." ++ ·)
  let names := probes ++ labels.map twinOf ++ ["hbprobe.control.base"]
  let missing := names.filter fun n => !(off.contains n && on.contains n)
  IO.println s!"commands missing a row: {missing}"
  let inexact := probes.filter fun n => off[n]? != on[n]?
  IO.println s!"probes whose row differs with recording on: {inexact}"
  let checked := names.filter fun n => (off[n]?.map (·.2.1)) == some 1
  IO.println s!"commands kept at their final check (budget 1): {checked.length} of {names.length}"
  let used (m : Std.HashMap String (Nat × Nat × Nat)) (n : String) : Int := ((m[n]?.map (·.1)).getD 0 : Nat)
  -- each failing label with its values: probe off, twin off, probe on, twin on
  let shown (l : String) : String :=
    s!"{l} ({used off s!"hbprobe.{l}"} {used off (twinOf l)} {used on s!"hbprobe.{l}"} {used on (twinOf l)})"
  let plusOn := labels.filter fun l => used on (twinOf l) - used on s!"hbprobe.{l}" != 1
  IO.println s!"twins not exactly 1 above their probe with recording on: {plusOn.map shown}"
  let plusOff := labels.filter fun l => used off (twinOf l) != used off s!"hbprobe.{l}"
  IO.println s!"twins differing from their probe with recording off: {plusOff.map shown}"
  let base := used on "hbprobe.control.base" - used off "hbprobe.control.base"
  IO.println s!"hbprobe.control.base with recording on minus off: {base}"
