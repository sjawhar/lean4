import Lake

/-!
LINUX-3839: a hit of the forwarded K key must remain distinct from a hit of L,
even when K returns L's job unchanged. M is created inside K before either hit.
-/

open System Lean Lake DSL

package storeOnceAlias

def gateFile (name : String) : IO FilePath := do
  let some dir ← IO.getEnv "STORE_ONCE_GATE_DIR"
    | throw <| IO.userError "STORE_ONCE_GATE_DIR is not set"
  return FilePath.mk dir / name

def hitsK : IO Bool := do
  return ← (← gateFile "forwarded-hit").pathExists

def caseName : IO String := do
  return if ← hitsK then "forwardedHit" else "aliasedJobForced"

def signal (name : String) : IO Unit := do
  IO.FS.writeFile (← gateFile name) ""

def event (line : String) : IO Unit := do
  IO.FS.withFile (← gateFile "events.log") .append (·.putStrLn line)

-- `IO.sleep` keeps its pool worker, while a pool task blocked in `IO.wait` lets the task manager
-- start another; so each latch polls on a dedicated thread and its caller waits for it. The
-- `FetchM` form runs inline (`toFnInline`): the caller holds its record while it waits, and `toFn`
-- would lease a new cell.
def onDedicated (loop : IO α) : IO α := do
  match ← IO.wait (← IO.asTask (prio := .dedicated) loop) with
  | .ok a => return a
  | .error e => throw e

def onDedicatedFetch (loop : FetchM α) : FetchM α :=
  .ofFn fun fetch pkg? stack store ctx log => do
    IO.wait (← BaseIO.asTask (prio := .dedicated) (loop.toFnInline fetch pkg? stack store ctx log))

def waitFor (name : String) : IO Unit := onDedicated do
  let file ← gateFile name
  let start ← IO.monoMsNow
  while !(← file.pathExists) do
    if (← IO.monoMsNow) - start ≥ 60000 then
      throw <| IO.userError s!"{← caseName}: gate timed out: {name}"
    IO.sleep 10

def checkCounts (key : BuildKey) (made joined : Nat) : FetchM Unit := do
  let (gotMade, gotJoined, _) ← reservationCounts key
  unless (gotMade, gotJoined) == (made, joined) do
    error s!"{← caseName}: {key}: expected counts {(made, joined)}, got {(gotMade, gotJoined)}"
  event s!"counts {key} reservations={gotMade} joins={gotJoined}"

def waitForWJoin (key : BuildKey) : FetchM Bool := onDedicatedFetch do
  let start ← IO.monoMsNow
  while true do
    let (made, joined, _) ← reservationCounts key
    if joined ≥ 1 then return true
    if ← (← gateFile "join-raised").pathExists then return false
    if (← IO.monoMsNow) - start ≥ 60000 then
      error s!"{← caseName}: W join latch timed out: {key}, reservations={made}, joins={joined}"
    IO.sleep 10
  return false

-- Registration maps the job's task, which would hide the alias these cases exercise.
abbrev bareTarget (α) (pkgName name : Name)
    [FormatQuery α] [FamilyDef (CustomData pkgName) name α]
    (f : NPackage pkgName → FetchM (Job α)) : TargetDecl :=
  let cfg := mkTargetJobConfig f
  .mk (.mk pkgName name .anonymous (.mk cfg) (by simp [Lake.Name.isAnonymous_iff_eq_anonymous])) rfl

def fetchOpaque (pkg : Package) (name : Name) : FetchM OpaqueJob := do
  let info := pkg.target name
  let job : Job (BuildData info.key) ← info.fetch
  return job.toOpaque

family_def l : CustomOut (__name__, `l) := Unit
abbrev l := bareTarget Unit __name__ `l fun _ => do
  event "alias creation l"
  Job.async (prio := .dedicated) do waitFor "release-l"
@[«target»] def lDecl : ConfigDecl := l.toConfigDecl

family_def m : CustomOut (__name__, `m) := Unit
abbrev m := bareTarget Unit __name__ `m fun pkg => do
  event "alias creation m"
  Job.async (prio := .dedicated) do
    waitFor "m-fetch-w"
    try
      discard (← fetchOpaque pkg `w).await
    catch pos =>
      signal "join-raised"
      throw pos
@[«target»] def mDecl : ConfigDecl := m.toConfigDecl

family_def k : CustomOut (__name__, `k) := Unit
abbrev k := bareTarget Unit __name__ `k fun _ => do
  event "alias creation k"
  discard <| m.fetch
  let job ← l.fetch
  event "alias K returns L unchanged"
  return job
@[«target»] def kDecl : ConfigDecl := k.toConfigDecl

family_def w : CustomOut (__name__, `w) := Unit
abbrev w := bareTarget Unit __name__ `w fun pkg => do
  event "alias creation w"
  if ← hitsK then
    discard <| k.fetch
    event "alias W hits K"
  else
    discard <| l.fetch
    event "alias W hits L"
  signal "w-hit"
  if ← waitForWJoin (pkg.target `w).key then
    checkCounts (pkg.target `w).key 1 1
  signal "release-l"
  return .pure ()
@[«target»] def wDecl : ConfigDecl := w.toConfigDecl

def runAlias (pkg : Package) (forwarded : Bool) : FetchM (Job Unit) := do
  if forwarded then signal "forwarded-hit"
  let jk ← k.fetch
  let jm ← m.fetch
  let jl ← l.fetch
  let jw : Job Unit ← Job.async (prio := .dedicated) do discard (← w.fetch).await
  let jw ← registerJob "alias W requester" jw
  waitFor "w-hit"
  signal "m-fetch-w"
  discard jm.await
  discard jw.await
  discard jl.await
  discard jk.await
  checkCounts (pkg.target `l).key 1 0
  checkCounts (pkg.target `m).key 1 0
  checkCounts (pkg.target `k).key 1 0
  event s!"{← caseName}: success"
  return .nil

target aliasedJobForced pkg : Unit := runAlias pkg false

target forwardedHit pkg : Unit := runAlias pkg true
