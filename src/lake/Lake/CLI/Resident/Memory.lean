/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.CLI.Resident.Dir
import Init.Data.String.Length
import Init.Data.String.Legacy
import Init.Data.String.TakeDrop
import Init.Data.String.Search

/-! # The resident process's reading of the pod's memory (S9)

Legion's memory guard reads `AnonPages` of `/proc/meminfo` and the cgroup's limit at each reading,
and acts at its line, a percent of the limit (`memoryguard.go`, `Guard.sample`). The resident process
reads the same two files and exits at its share, below that line. The reading is on only where
`MemTotal` is at most the limit, as under gVisor, where `/proc/meminfo` is the pod's; elsewhere the
file is the node's. Until the process's first read of `/proc/meminfo` has ended, its reading is the
one that the limit alone gives (`pendingReading`), which is off.
-/

open System Lean

namespace Lake.Resident

/-- A limit at or above this is no limit (the guard's `noLimit`). -/
def noLimit : Nat := 2 ^ 62

/-- The settings of the reading (each a `LAKE_RESIDENT_*` variable; unset means the default). -/
public structure MemorySettings where
  /-- `LAKE_RESIDENT_MEMINFO`, else `/proc/meminfo`. -/
  meminfo : FilePath
  /-- `LAKE_RESIDENT_MEMINFO_DELAY_MS`: test setting, milliseconds waited after each read; unset adds no wait. -/
  delayMs : Nat
  /-- `LAKE_RESIDENT_MEMLIMIT`; unset, cgroup v1's file where it reads, else cgroup v2's. -/
  limitFile? : Option FilePath
  /-- `LAKE_RESIDENT_MEMORY_SHARE`: the share, in percent of the limit. -/
  sharePercent? : Option Nat
  /-- `LAKE_RESIDENT_GUARD_PERCENT`: the guard's line, in percent of the limit. -/
  guardPercent : Nat
  /-- `LAKE_RESIDENT_MEMORY_MARGIN`: the bytes below the guard's line of the default share. -/
  margin : Nat

public def MemorySettings.read : BaseIO MemorySettings := do
  return {
    meminfo := (← envPath? "LAKE_RESIDENT_MEMINFO").getD defaultMeminfo
    delayMs := (← envNat? "LAKE_RESIDENT_MEMINFO_DELAY_MS").getD 0
    limitFile? := ← envPath? "LAKE_RESIDENT_MEMLIMIT"
    sharePercent? := ← envNat? "LAKE_RESIDENT_MEMORY_SHARE"
    guardPercent := (← envNat? "LAKE_RESIDENT_GUARD_PERCENT").getD defaultGuardPercent
    margin := (← envNat? "LAKE_RESIDENT_MEMORY_MARGIN").getD defaultMemoryMargin
  }

/-- One reading of the pod's memory, and why it is on or off. -/
public structure MemoryReading where
  on : Bool
  why : String
  limit? : Option Nat := none
  guardLine? : Option Nat := none
  /-- The share, in bytes: the process exits once `AnonPages` reaches it. -/
  share? : Option Nat := none
  /-- `AnonPages`, in bytes. -/
  anonPages : Nat := 0

/-- The record's `memory` object. -/
public def MemoryReading.toJson (r : MemoryReading) : Json :=
  Json.mkObj [("on", Json.bool r.on), ("why", Json.str r.why), ("limit", Lean.toJson r.limit?),
    ("guardLine", Lean.toJson r.guardLine?), ("share", Lean.toJson r.share?)]

/-- Whether the reading is on and `AnonPages` has reached the share. -/
public def MemoryReading.over (r : MemoryReading) : Bool :=
  r.on && r.share?.any (r.anonPages ≥ ·)

/-- `percent` of `limit`, rounded down as the guard rounds it (`share`). -/
def percentOf (limit percent : Nat) : Nat :=
  limit / 100 * percent + limit % 100 * percent / 100

/-- The value of `key`'s line of a `/proc/meminfo`, in bytes: a number of `kB`, or of bytes with no unit. -/
def meminfoBytes? (text key : String) : Option Nat := do
  let line ← (text.splitOn "\n").find? (·.startsWith (key ++ ":"))
  match ((line.drop (key.length + 1)).toString.splitOn " ").filter (!·.isEmpty) with
  | [n] => n.toNat?
  | [n, "kB"] => (· * 1024) <$> n.toNat?
  | _ => none

/-- The limit's file and its text: `limitFile?`, else cgroup v1's file where it reads, else cgroup v2's. -/
def readLimit (s : MemorySettings) : BaseIO (Except String (FilePath × String)) := do
  let files := match s.limitFile? with
    | some file => #[file]
    | none => #[cgroupV1Limit, cgroupV2Limit]
  let mut errors : Array String := #[]
  for file in files do
    match ← (IO.FS.readFile file).toBaseIO with
    | .ok text => return .ok (file, text)
    | .error e => errors := errors.push s!"{file}: {e}"
  return .error s!"no readable limit: {"; ".intercalate errors.toList}"

/-- The memory limit, with the guard's line and the share that it gives. -/
structure MemoryLimit where
  file : FilePath
  limit : Nat
  guardLine : Nat
  share : Nat
  /-- Why the share is what it is: its setting, or the default's rule. -/
  shareWhy : String

/-- Reads the limit (`readLimit`) and gives the guard's line and the share; else why the reading is off. -/
def readMemoryLimit (s : MemorySettings) : BaseIO (Except String MemoryLimit) := do
  let (file, limitText) ← match ← readLimit s with
    | .ok r => pure r
    | .error why => return .error why
  let limitText := limitText.trimAscii.toString
  let some limit := limitText.toNat?
    | return .error s!"no readable limit in {file}: it reads {limitText}"
  if limit == 0 then return .error s!"no readable limit in {file}: it reads 0"
  if limit ≥ noLimit then return .error s!"the limit {limit} in {file} is no limit"
  let guardLine := percentOf limit s.guardPercent
  let (share, shareWhy) := match s.sharePercent? with
    | some p => (percentOf limit p, s!"LAKE_RESIDENT_MEMORY_SHARE, {p}% of the limit")
    | none => (guardLine - s.margin,
      s!"the guard's line, {s.guardPercent}% of the limit, less {s.margin} bytes")
  return .ok {file, limit, guardLine, share, shareWhy}

/-- Reads the files for `readMemory`, including each reason the reading is off. -/
def readMemoryFiles (s : MemorySettings) : BaseIO MemoryReading := do
  let text ← match ← (IO.FS.readFile s.meminfo).toBaseIO with
    | .ok text => pure text
    | .error e => return {on := false, why := s!"no readable AnonPages in {s.meminfo}: {e}"}
  let some memTotal := meminfoBytes? text "MemTotal"
    | return {on := false, why := s!"no MemTotal line in {s.meminfo}"}
  let some anonPages := meminfoBytes? text "AnonPages"
    | return {on := false, why := s!"no AnonPages line in {s.meminfo}"}
  let l ← match ← readMemoryLimit s with
    | .ok l => pure l
    | .error why => return {on := false, why}
  if memTotal > l.limit then
    return {
      on := false, limit? := some l.limit, guardLine? := some l.guardLine, share? := some l.share
      why := s!"MemTotal of {s.meminfo}, {memTotal} bytes, is above the limit in {l.file}, {l.limit} \
        bytes: that file is the node's, not the pod's"
    }
  return {
    on := true, limit? := some l.limit, guardLine? := some l.guardLine, share? := some l.share, anonPages
    why := s!"MemTotal of {s.meminfo}, {memTotal} bytes, is at most the limit in {l.file}, {l.limit} \
      bytes, so its AnonPages is the pod's; the share is {l.shareWhy}"
  }

/--
The reading before the first read of `meminfo` has ended: the limit, the guard's line and the share, which the limit
alone gives, and off, since only `MemTotal` tells whether `AnonPages` is the pod's. Being off, it never reaches the
share (`MemoryReading.over`).
-/
public def pendingReading (s : MemorySettings) : BaseIO MemoryReading := do
  let pending := s!"the first read of {s.meminfo} has not ended"
  match ← readMemoryLimit s with
  | .error why => return {on := false, why := s!"{pending}; {why}"}
  | .ok l => return {
      on := false, limit? := some l.limit, guardLine? := some l.guardLine, share? := some l.share
      why := s!"{pending}, so whether its AnonPages is the pod's is not known yet and the reading is off; the \
        limit in {l.file} is {l.limit} bytes, and the share is {l.shareWhy}"
    }

/-- Reads `AnonPages` and the limit, as the guard reads them, then waits for the test setting's delay, if any. -/
public def readMemory (s : MemorySettings) : BaseIO MemoryReading := do
  let reading ← readMemoryFiles s
  if s.delayMs > 0 then IO.sleep s.delayMs.toUInt32
  return reading

end Lake.Resident
