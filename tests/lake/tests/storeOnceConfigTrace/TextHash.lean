module
import Lake.Build.Trace
import Lake.Util.JsonObject

/-! Rewrites only the configuration hash to the pre-interface-version value for LINUX-3839. -/

open Lake Lean System

public def main (args : List String) : IO Unit := do
  let [configFile, traceFile] := args
    | throw <| IO.userError "usage: TextHash.lean <lakefile> <trace>"
  let configHash ← computeTextFileHash configFile
  let json ← IO.ofExcept <| Json.parse (← IO.FS.readFile traceFile)
  let obj ← IO.ofExcept <| JsonObject.fromJson? json
  let previous ← IO.ofExcept <| obj.getAs Hash "configHash"
  IO.println s!"configHash: {previous} -> {configHash} (plain text)"
  IO.FS.writeFile traceFile <| (toJson (obj.insert "configHash" configHash)).pretty ++ "\n"
