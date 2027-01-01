module
import all Lake.Build.RemoteExec

/-! A recovery probe can publish its decision while the task pool waits for it (INFRA-9385). -/

open Lake System

public def main (args : List String) : IO Unit := do
  let [work, bin, sysroot, githash] := args | throw (IO.userError "expected work, bin, sysroot and githash")
  let work := FilePath.mk work
  let sysroot := FilePath.mk sysroot
  let cfg : RemoteExecConfig := { endpoint := "grpc://fake:1", reclientDir := FilePath.mk bin }
  let toolchain := "sha256:0000000000000000000000000000000000000000000000000000000000000001"
  let client := mkRemoteClient cfg sysroot toolchain githash
  let session : RemoteSession := { cfg, client, sysroot, toolchain, leanGithash := githash }
  remoteDecisionRef.atomically (set (some (SessionDecision.unreachable "the service stopped answering")))
  let verdicts ← remoteVerdicts
  let probe ← BaseIO.asTask (recheckService session verdicts) (prio := .dedicated)
  -- The fixture releases the child after the pool worker has started taking the decision lock.
  for _ in [:1500] do
    if ← (work / "probe-ready").pathExists then break
    IO.sleep 10
  unless ← (work / "probe-ready").pathExists do
    throw (IO.userError "the recovery probe did not reach rewrapper")
  let entered ← IO.Promise.new
  let other ← BaseIO.asTask do
    entered.resolve ()
    remoteDecision?
  discard <| IO.wait entered.result?
  IO.FS.writeFile (work / "probe-release") ""
  let out ← IO.getStdout
  out.putStrLn "recovery probe released with the only pool worker waiting for the decision"
  out.flush
  let d ← IO.wait probe
  let otherDecision ← IO.wait other
  shutdownRemote
  unless (d matches .active) && (otherDecision matches some .active) do
    throw (IO.userError "both callers must see the recovered service")
  IO.println "recovery probe published the active decision"
