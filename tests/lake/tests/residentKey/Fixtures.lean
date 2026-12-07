import Lake.CLI.Resident.Key

/-!
Checks the parsing of the `/proc` files that a resident Lake process's key and Lake build read
(`Lake.Resident.readKey`, `Lake.Resident.lakeBuildFiles`) on the files of `fixtures/`, captured under
runc and gVisor: `/proc/self/limits`, also under `ulimit -f 1000`; `/proc/self/status`, also under
`trap '' XFSZ`; and `/proc/<pid>/maps` of a release's stub `lake` and of a static `lake`. The first
argument is the directory of the fixtures.
-/

open System Lake.Resident

def check (ok : Bool) (message : String) : IO Unit := do
  unless ok do throw <| IO.userError message

/-- The hash of a key that differs from another only by its limits and its `SigIgn` line. -/
def keyHash (limits : String) (sigIgn? : Option String) : String :=
  Key.hash {env := #[], limits, sigIgn?, toolchainFile? := none, sysroot := ""}

/-- The shared libraries of its `lib` directory that a release's stub `lake` maps. -/
def releaseLibs : Array String := #[
  "libInit_shared.so", "libLake_shared.so", "libcrypto.so.3", "libgcc_s.so.1", "libgmp.so.10",
  "libleanshared.so", "libleanshared_1.so", "libleanshared_2.so", "libssl.so.3", "libstdc++.so.6",
  "libuv.so.1"]

def main (args : List String) : IO Unit := do
  let dir : FilePath := args.headD "fixtures"
  let read (name : String) : IO String := IO.FS.readFile (dir / name)
  for kernel in ["gvisor", "runc"] do
    let limits ← read s!"limits-{kernel}.txt"
    let fsize ← read s!"limits-fsize-{kernel}.txt"
    check (keyHash limits none != keyHash fsize none) s!"{kernel}: `ulimit -f 1000` leaves the key unchanged"
  -- runc gives `SigIgn`, where `trap '' XFSZ` sets the bit of signal 25
  let plain? := sigIgnOf? (← read "status-runc.txt")
  let xfsz? := sigIgnOf? (← read "status-xfsz-runc.txt")
  check (plain? == some "SigIgn:\t0000000000000000") s!"status-runc.txt: SigIgn {plain?}"
  check (xfsz? == some "SigIgn:\t0000000001000000") s!"status-xfsz-runc.txt: SigIgn {xfsz?}"
  let limits ← read "limits-runc.txt"
  check (keyHash limits plain? != keyHash limits xfsz?) "runc: `trap '' XFSZ` leaves the key unchanged"
  -- gVisor gives no `SigIgn`
  for name in ["status-gvisor.txt", "status-xfsz-gvisor.txt"] do
    let sigIgn? := sigIgnOf? (← read name)
    check sigIgn?.isNone s!"{name}: SigIgn {sigIgn?}"
  -- Each fixture's install prefix: the parent of the `bin` directory of the `lake` it ran
  let releases := [
    ("maps-release-gvisor.txt", "/legion/scratch/tmp/impl-2856/pod/rel"),
    ("maps-release-runc.txt", "/scratch/rel")]
  for (name, pfx) in releases do
    let paths := lakeBuildPaths (FilePath.mk s!"{pfx}/bin/lake") (← read name)
    let want := (#["bin/lake"] ++ releaseLibs.map ("lib/" ++ ·)).map (s!"{pfx}/" ++ ·)
    check (paths == want.qsort (· < ·)) s!"{name}: {paths}"
  let statics := [
    ("maps-static-gvisor.txt", "/legion/scratch/tmp/impl-2856/pod/arm-base2854"),
    ("maps-static-runc.txt", "/scratch/static")]
  for (name, pfx) in statics do
    let paths := lakeBuildPaths (FilePath.mk s!"{pfx}/bin/lake") (← read name)
    check (paths == #[s!"{pfx}/bin/lake"]) s!"{name}: {paths}"
  IO.println "residentKey fixtures: ok"
