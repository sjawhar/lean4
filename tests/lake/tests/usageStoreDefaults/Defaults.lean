import Lake.Config.Env
import Lake.Config.InstallPath

/-!
Prints what `Lake.Env.compute` makes of this process's environment with Lake's usage-store defaults read from the
directory `DIR` (the first argument; the test-only `settingsDir` of `Env.compute`): one line
`remoteCache=<value> lakeConfig=<value> tokenCmd=<value>`, `-` for none.
-/

open Lake

def main (args : List String) : IO UInt32 := do
  let some dir := args[0]? | IO.eprintln "usage: Defaults.lean DIR"; return 2
  let (elan?, some lean, some lake) ← findInstall?
    | IO.println "UNKNOWN: no Lean or Lake installation found"; return 2
  match ← (Env.compute lake lean elan? (settingsDir := dir)).toBaseIO with
  | .error e =>
    IO.println s!"UNKNOWN: {e}"
    return 2
  | .ok env =>
    let show? (v? : Option String) := v?.getD "-"
    IO.println s!"remoteCache={show? env.remoteCache?} lakeConfig={show? (env.lakeConfig?.map (·.toString))} \
      tokenCmd={show? env.cacheTokenCmd?}"
    return 0
