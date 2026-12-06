import Lean
/-! Each `ModuleUsage.usageVersion` names exactly one `.usage` format: the fields `writeUsage` writes at the current
version must be the ones this table records for it, and no two versions in the table share a field set. A change to
the fields must bump the version and add a row, so that two toolchains that write different formats never read each
other's sidecars as their own. Also check the frontend's source evidence and masked digest. -/

open Lean

/-- Every `.usage` format with the top-level fields it writes. -/
def formats : List (Nat × List String) := [
  (12, ["closure", "digested", "extra", "importedClosures", "importedDigests", "moduleDigest", "noskip", "own",
    "provides", "providesDigest", "resolved", "resolvedAll", "specKeys", "specLookups", "used", "version"]),
  (13, ["closure", "digested", "extra", "importedClosures", "importedDigests", "indirect", "moduleDigest", "noskip",
    "own", "provides", "providesDigest", "resolved", "resolvedAll", "specKeys", "specLookups", "used", "version"]),
  (14, ["closure", "digested", "extra", "importedClosures", "importedDigests", "indirect", "moduleDigest", "noskip",
    "own", "provides", "providesDigest", "resolvedAll", "resolvedDigest", "specKeys", "specLookups", "used",
    "version"]),
  (16, ["closure", "digested", "extra", "importedClosures", "importedDigests", "indirect", "moduleDigest", "noskip",
    "own", "provides", "providesDigest", "resolvedAll", "resolvedDigest", "source", "specKeys", "specLookups", "used",
    "version"])]

private def compileUsage (dir : System.FilePath) (text : String) : IO Json := do
  IO.FS.writeFile (dir / "A.lean") text
  let out ← IO.Process.output
    { cmd := "lean", args := #[s!"--root={dir}", "-o", "A.olean", "--usage=A.usage", "A.lean"], cwd := dir }
  unless out.exitCode = 0 do
    throw <| IO.userError s!"lean failed ({out.exitCode}):\n{out.stdout}\n{out.stderr}"
  IO.ofExcept <| Json.parse (← IO.FS.readFile (dir / "A.usage"))

#eval show IO Unit from IO.FS.withTempDir fun dir => do
  let j ← compileUsage dir "def a := 1\n"
  let kvs ← IO.ofExcept j.getObj?
  let fields := (kvs.foldl (fun acc k _ => acc.push k) #[]).qsort (· < ·) |>.toList
  let v := ModuleUsage.usageVersion
  let written := (j.getObjValAs? Nat "version").toOption == some v
  let tableMatch := formats.lookup v == some fields
  let sets := formats.map (·.2)
  let distinctVersions := (formats.map (·.1)).eraseDups.length == formats.length
  let distinctSets := sets.eraseDups.length == sets.length
  IO.println s!"version {v} written {written}"
  IO.println s!"fields match the table: {tableMatch}"
  IO.println s!"versions distinct: {distinctVersions} field sets distinct: {distinctSets}"

#eval show IO Unit from IO.FS.withTempDir fun dir => do
  let leading := "-- before the header\n"
  let header := leading ++ "import Lean\nopen Lean"
  let trivia := "\n/- outer /- inner -/ Z -/\n"
  let probe := header.utf8ByteSize + "\n/- outer ".utf8ByteSize
  let commands := r#"run_cmd do
  let map ← getFileMap
  let env ← getEnv
  let ctx := Parser.InputContext.mk map.source "<alternate>" (fileMap := map)
  let probe : Nat := PROBE
  let state := (Parser.mkParserState map.source).setPos ⟨probe⟩
  let scan := Parser.whitespace.run ctx { env, options := {} } (Parser.getTokenTable env) state
  unless !scan.hasError && scan.pos.byteIdx == probe + 12 do
    throwError "unexpected alternate scan"

#eval show IO Unit from do
  let started ← (ModuleUsage.startSourceWatch "replacement" "").toBaseIO
  let stopped ← ModuleUsage.stopSourceWatch.toBaseIO
  match started, stopped with
  | .error _, .error _ => pure ()
  | _, _ => throw <| IO.userError "the test API overrode the frontend source watch"
"#
  let commands := commands.replace "PROBE" (toString probe)
  let exit := "#exit"
  let exitTrivia := " -- end of parsed input\n"
  let parsed := header ++ trivia ++ commands ++ exit ++ exitTrivia
  let text := parsed ++ "ignored : this is not a Lean command\n"
  let j ← compileUsage dir (text.replace "\n" "\r\n")
  let record ← IO.ofExcept <| j.getObjValAs? ModuleUsage.SourceRecord "source"
  let tail := parsed.utf8ByteSize
  let expected : Array ModuleUsage.SourceComment := #[
    ⟨0, leading.utf8ByteSize, .line⟩,
    ⟨header.utf8ByteSize, header.utf8ByteSize + trivia.utf8ByteSize, .whitespace⟩,
    ⟨tail - exitTrivia.utf8ByteSize, tail, .whitespace⟩]
  unless record.bytes == text.utf8ByteSize && record.tail == tail &&
      record.comments == expected && record.whole.isEmpty do
    throw <| IO.userError s!"bad source evidence: {(toJson record).compress}"
  let readAt i := record.reads.any fun (a, b) => a ≤ i && i < b
  unless (List.range 13).all (fun i => readAt (probe + i)) && !readAt (probe - 1) &&
      !readAt (probe + 13) do
    throw <| IO.userError s!"alternate scan lost reads or recorded the full trivia: {repr record.reads}"
  let some mask := record.mask? | throw <| IO.userError "watched source has no masked digest"
  unless (record.mask text).toOption == some mask do
    throw <| IO.userError "masked digest does not describe the normalized compile input"

#eval show IO Unit from IO.FS.withTempDir fun dir => do
  let text := "def a := 1 -- é\n#exit\nignored old\n"
  let first ← compileUsage dir text
  -- The frontend can read past `#exit`; the `o` is observed, but the following two letters are not.
  let edited ← compileUsage dir "def a := 1 -- ø\n#exit\nignored oLD\n"
  unless first.compress == edited.compress do
    let fields ← IO.ofExcept first.getObj?
    let changed := fields.foldl (fun acc k v => if (edited.getObjVal? k).toOption == some v then acc
      else acc.push k) #[]
    let firstSource ← IO.ofExcept <| first.getObjVal? "source"
    let editedSource ← IO.ofExcept <| edited.getObjVal? "source"
    throw <| IO.userError s!"editing unread bytes changed {changed}; source: {firstSource.compress} → {editedSource.compress}"
  let mask (j : Json) : IO ModuleUsage.Digest := do
    let record ← IO.ofExcept <| j.getObjValAs? ModuleUsage.SourceRecord "source"
    let some digest := record.mask? | throw <| IO.userError "watched source has no masked digest"
    return digest
  let original ← mask first
  for (what, changed) in [
      ("command bytes", "def a := 2 -- é\n#exit\nignored old\n"),
      ("unread character widths", "def a := 1 -- ab\n#exit\nignored old\n"),
      ("observed tail bytes", "def a := 1 -- é\n#exit\nignored nld\n")] do
    unless (← mask (← compileUsage dir changed)) != original do
      throw <| IO.userError s!"masked digest did not distinguish {what}"

#eval show IO Unit from do
  let old : ModuleSetup := { name := `A }
  let j := toJson old
  let decoded ← IO.ofExcept <| fromJson? (α := ModuleSetup) j
  unless decoded.sourceWatchLibraries?.isNone && !(j.getObjVal? "sourceWatchLibraries").isOk do
    throw <| IO.userError "old setup did not decode without native provenance"
  let paths : Array System.FilePath := #["libB", "libC"]
  let j := toJson { old with sourceWatchLibraries? := some paths }
  let decoded ← IO.ofExcept <| fromJson? (α := ModuleSetup) j
  unless decoded.sourceWatchLibraries? == some paths do
    throw <| IO.userError "setup native provenance did not round trip in order"
