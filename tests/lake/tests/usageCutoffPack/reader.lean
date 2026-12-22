import Lake.Build.UsagePack
/-!
The reader of a usage-cutoff pack (`Lake.UsagePack.readSidecar`), on the files that `test.sh` (e) makes in `reader/`:

* `big.usepack`, one byte larger than `maxWhole` (the bound of Lean's whole-file reader), with its `.usekey` intact
  and a header whose lengths add up to its size: `invalid` for every record, whether the read is the key read (which
  has the file's size), the whole read (which Lean's reader refuses), or a whole read that returned that many bytes
  (`partOf`: Lean's reader can return more than its bound where it cannot read the size of the file it opened).
* `edge.usepack`, of `maxWhole` bytes exactly and valid: read.
* `locked-big.usepack` and `locked-small.usepack`, which this user may not read (absent when the test runs as root):
  every read throws the file system's error. An error of the file system is never taken for the bound.

It also writes packs of its own (format 3): one that holds its parts, and one that names the key's views, its `.usage`
and its `.resolved` by the build service's digests (`PartData.remote`), each read back part by part (the second as
`remote` with the digest it was written with); and the second with its header turned into format 1, which reads as
`invalid` for every part.

It also checks the line by which a usage-index entry names a compact record the build service holds
(`compactFileBytes`, `compactRef?`): the line reads back as its digest, and nothing else reads as a digest (a record's
own bytes, an empty file, the line without its newline or with one byte more, another version, upper-case hex, a size
with a leading zero).
-/
open Lake Lake.UsagePack System

def check (ok : Bool) (what : String) : IO Unit :=
  unless ok do throw <| IO.userError s!"failed: {what}"

def kind : Read → String
  | .found bytes .. => s!"found {bytes.size}"
  | .remote d .. => s!"remote {d}"
  | .absent => "absent"
  | .invalid _ reason => s!"invalid: {reason}"

def tooLarge : String := s!"invalid: it is larger than the {maxWhole} bytes that Lake reads of a record file"

#eval show IO Unit from do
  let dir : FilePath := "reader"
  let key ← IO.FS.readBinFile (dir / "key")
  -- a pack this module writes is read back
  write (dir / "ok.usepack") (some key) (some (.held "views".toUTF8)) (some (.held "usage".toUTF8)) none
  check (kind (← readSidecar (dir / "ok.usekey")) == s!"found {key.size}") "ok.usekey"
  check (kind (← readSidecar (dir / "ok.usekeyviews")) == "found 5") "ok.usekeyviews"
  check (kind (← readSidecar (dir / "ok.usage")) == "found 5") "ok.usage"
  check (kind (← readSidecar (dir / "ok.resolved")) == "absent") "ok.resolved"
  -- a pack that names its views, `.usage` and `.resolved` by the build service's digests holds the key alone
  let u : RemoteExec.Digest := ⟨"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", 1234⟩
  let v : RemoteExec.Digest := ⟨"fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210", 98765⟩
  let w : RemoteExec.Digest := ⟨"00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff", 4321⟩
  write (dir / "ref.usepack") (some key) (some (.remote w)) (some (.remote u)) (some (.remote v))
  check (kind (← readSidecar (dir / "ref.usekey")) == s!"found {key.size}") "ref.usekey"
  for (ext, d) in [("usekeyviews", w), ("usage", u), ("resolved", v)] do
    let r ← readSidecar (dir / s!"ref.{ext}")
    check (kind r == s!"remote {d}") s!"ref.{ext}: {kind r}"
  let ref ← IO.FS.readBinFile (dir / "ref.usepack")
  let header := String.fromUTF8! (ref.extract 0 (((List.range ref.size).find? (ref[·]! == 10)).getD 0))
  let want := s!"lake-usepack 3 k={key.size}:{(Lean.ModuleUsage.Digest.ofBytes key).hex} w=4321@{w.hash} " ++
    s!"u=1234@{u.hash} v=98765@{v.hash}"
  check (header == want) s!"ref.usepack header: {header}"
  check (ref.size == header.utf8ByteSize + 1 + key.size) s!"ref.usepack has {ref.size} bytes"
  -- the same pack in format 1, which named no part by a digest: invalid for every part
  IO.FS.writeBinFile (dir / "old.usepack") ("lake-usepack 1".toUTF8 ++ ref.extract 14 ref.size)
  for ext in ["usekey", "usekeyviews", "usage", "resolved"] do
    let r ← readSidecar (dir / s!"old.{ext}")
    check (kind r == "invalid: not a pack of this format") s!"old.{ext}: {kind r}"
  -- a usage-index entry's ref to a compact record the build service holds reads back as exactly its digest
  let line := compactFileBytes (.remote u)
  check (String.fromUTF8! line == s!"lake-compact-ref 1 {u.hash}/1234\n") "compact ref line"
  check (compactRef? line == some u) "compact ref round trip"
  let notRefs : List (String × ByteArray) := [
    ("held record", compactFileBytes (.held key)), ("empty", .empty), ("no newline", line.extract 0 (line.size - 1)),
    ("one byte more", line.push 10), ("version 2", s!"lake-compact-ref 2 {u}\n".toUTF8),
    ("upper-case hex", s!"lake-compact-ref 1 {u.hash.toUpper}/1234\n".toUTF8),
    ("leading zero", s!"lake-compact-ref 1 {u.hash}/01234\n".toUTF8)]
  for (what, bytes) in notRefs do
    check (compactRef? bytes).isNone s!"compactRef? of {what}"
  -- larger than the bound: invalid for every record
  for ext in ["usekey", "usage", "resolved"] do
    let r ← readSidecar (dir / s!"big.{ext}")
    check (kind r == tooLarge) s!"big.{ext}: {kind r}"
  let bytes ← IO.FS.readBinFile (dir / "big.usepack")
  check (bytes.size == maxWhole + 1) s!"big.usepack has {bytes.size} bytes"
  for p in [Part.usekey, Part.usage, Part.resolved] do
    let r := partOf (dir / "big.usepack") bytes bytes.size p none
    check (kind r == tooLarge) s!"partOf of big.usepack read whole: {kind r}"
  -- of the bound exactly: read
  let edge ← IO.FS.readBinFile (dir / "edge.usepack")
  check (edge.size == maxWhole) s!"edge.usepack has {edge.size} bytes"
  check (kind (← readSidecar (dir / "edge.usekey")) == s!"found {key.size}") "edge.usekey"
  match ← readSidecar (dir / "edge.usage") with
  | .found u .. => check (u.size > maxWhole - 1000 - key.size) s!"edge.usage has {u.size} bytes"
  | r => check false s!"edge.usage: {kind r}"
  -- a file the user may not read: the file system's error, for a pack of any size
  if (← (dir / "locked-big.usepack").pathExists) then
    for f in ["locked-big.usekey", "locked-big.usage", "locked-big.resolved", "locked-small.usekey",
        "locked-small.usage"] do
      match ← (readSidecar (dir / f)).toBaseIO with
      | .error (.permissionDenied ..) => pure ()
      | .error e => check false s!"{f}: {e}"
      | .ok r => check false s!"{f}: {kind r}"
  IO.println "ok"
