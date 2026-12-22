import Lake.Build.Context
/-!
A file's stamp (`Lean.ModuleUsage.FileStamp`) holds its kind (`st_mode & S_IFMT`), as the identity of an import does
(`Lake.ModuleReads.stateOf`). Lake reuses a file's hash only while the file's whole stamp is the recorded one: the
build's memo and the workspace's digest log (`Lake.stampedDigestStamped`, `Lake.DigestLog`). So a path that changed kind
with the same device, inode, size and times is hashed again.
-/
open Lake System Lean.ModuleUsage

def check (ok : Bool) (what : String) : IO Unit :=
  unless ok do throw <| IO.userError s!"failed: {what}"

/-- `v` as eight little-endian bytes, as `DigestLog` writes it. -/
def putU64 (b : ByteArray) (v : UInt64) : ByteArray := Id.run do
  let mut b := b
  for i in [0:8] do b := b.push (v >>> (8 * i).toUInt64).toUInt8
  return b

#eval show IO Unit from do
  let dir : FilePath := "stamp-kind"
  IO.FS.createDirAll (dir / "d")
  let f := dir / "f"
  IO.FS.writeFile f "f"
  let some sf ← fileStamp f | throw <| IO.userError "no stamp of a file"
  let some sd ← fileStamp (dir / "d") | throw <| IO.userError "no stamp of a directory"
  check (sf.kind == 0o100000) s!"a regular file's kind is S_IFREG, not {sf.kind}"
  check (sd.kind == 0o040000) s!"a directory's kind is S_IFDIR, not {sd.kind}"
  -- a path of another kind with the same device, inode, size and times has another stamp, so no hash is reused for it
  check ({sf with kind := sd.kind} != sf) "a stamp that differs only in its kind is another stamp"
  -- the digest log keeps the kind
  let d : Digest := ⟨1, 2⟩
  let (recs, _) := DigestLog.decode (DigestLog.encode f sf d)
  check (recs.size == 1 && recs[0]!.2.1 == sf && recs[0]!.2.2 == d) "the log keeps a stamp with its kind"
  -- and takes no record of the format without it (magic 1, seven stamp fields), whose stamp could match any kind
  let p := f.toString.toUTF8
  let old := putU64 (putU64 .empty 0x01474b4447534b4c) p.size.toUInt64 |>.append p
  let old := [sf.dev, sf.ino, sf.size, sf.mtimeSec, sf.mtimeNsec, sf.ctimeSec, sf.ctimeNsec, d.hi, d.lo].foldl
    putU64 old
  let old := putU64 old old.hash
  check (DigestLog.decode old).1.isEmpty "a record without the kind is not taken"
  IO.println "ok"
