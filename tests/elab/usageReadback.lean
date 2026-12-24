import Lake
/-! The toolchain build's readback of a toolchain module (C3 step 4): `lean --qcontrib-readback` reads a module's
written parts and its source header back into its `reconstructed` contribution record, whose items an importer's trace
writer computes with the same functions over the data it loaded (C1 R2), so that Lake's self-check (D8) holds over a
toolchain module's record.

- Each record decodes with `provenance` `reconstructed`, no seal names, `complete`, its output binding the SHA-256 of
  each part it read, and `sealedInternals` exactly for a module of `Lean.sealedDataReaders` (`Lean.Environment`).
- `prelude` comes from the source header, not from the written imports: a fixture that says `prelude` and imports both
  `Init` variants explicitly writes the same imports as one that says nothing, and only the first reads back `prelude`.
- The self-check of a compile whose closure is `Init.Prelude` alone, over `Init.Prelude`'s record (Lake's answerer,
  `Lake.Usage.SelfCheck.compare`), finds no miss; over the record read back with the exported part where the private part
  belongs, it finds one, and over the record read back with a stale IR part (`Init.Core`'s) it finds one. -/
open Lean ModuleUsage System

def require (ok : Bool) (msg : String) : IO Unit := unless ok do throw (IO.userError msg)

def lean (dir : FilePath) (args : Array String) : IO Unit := do
  let inherited := (← IO.getEnv "LEAN_PATH").getD ""
  let path := SearchPath.toString ([dir] ++ SearchPath.parse inherited)
  let out ← IO.Process.output { cmd := "lean", cwd := dir, env := #[("LEAN_PATH", some path)], args }
  require (out.exitCode == 0) s!"lean {args} failed ({out.exitCode}):\n{out.stdout}\n{out.stderr}"

/-- Copies the parts of toolchain module `m` that the toolchain holds from `lib` to `dir`, at the same relative path;
`privateFrom` plants another part as the private one, and `irOf` plants another module's IR parts. -/
def copyParts (lib dir : FilePath) (m : Name) (privateFrom : String := "olean.private") (irOf : Name := m) :
    IO FilePath := do
  let olean := modToFilePath dir m "olean"
  if let some p := olean.parent then IO.FS.createDirAll p
  for ext in toolchainPartExts do
    let fromExt := if ext == "olean.private" then privateFrom else ext
    let src := modToFilePath lib (if ext == "ir" || ext == "ir.sig" then irOf else m) fromExt
    if (← src.pathExists) then IO.FS.writeBinFile (modToFilePath dir m ext) (← IO.FS.readBinFile src)
  return olean.withExtension ""

def readBack (dir : FilePath) (rows : Array (Name × FilePath × FilePath)) : IO Unit := do
  IO.FS.writeFile (dir / "readback.list") <| String.join <| rows.toList.map fun (m, src, base) =>
    s!"{m}\t{src}\t{base}\n"
  lean dir #[s!"--qcontrib-readback={dir / "readback.list"}"]

def record (base : FilePath) : IO Contrib := do
  IO.ofExcept <| Contrib.decode? (← IO.FS.readBinFile ⟨base.toString ++ ".qcontrib"⟩)

/-- The self-check of the trace `t` of a compile with header imports `imports` (not a `module` file), whose closure's
records are read from `dir`. -/
def selfCheck (dir : FilePath) (t : Trace) (imports : Array Import) : IO Lake.Usage.SelfCheck := do
  let contrib : Lake.Usage.ContribSource := fun m => do
    let path := modToFilePath dir m "qcontrib"
    let bytes ← IO.FS.readBinFile path
    return { contrib := ← IO.ofExcept (Contrib.decode? bytes), sha256 := Lake.sha256Bytes bytes, path }
  let closure ← Lake.Usage.Closure.ofSetup { name := t.module } contrib imports false
  let answerer ← Lake.Usage.Answerer.ofClosure closure Lean.githash (← Lake.Usage.Memo.new) fun _ => none
  Lake.Usage.SelfCheck.compare t answerer

def mainSrc : String := "prelude
import Init.Prelude
def b : Nat := Nat.succ Nat.zero
def c (n : Nat) : Nat := Nat.add n b
theorem t (a d : Nat) (h : Eq a d) : Eq (Nat.succ a) (Nat.succ d) := congrArg Nat.succ h
"

#eval show IO Unit from IO.FS.withTempDir fun dir => do
  let lib ← getLibDir (← getBuildDir)
  let src : FilePath := (← IO.currentDir) / ".." / ".." / "src"
  unless (← (src / "Init" / "Prelude.lean").pathExists) do
    IO.println s!"UNKNOWN: no {src / "Init" / "Prelude.lean"}"
    return
  -- toolchain modules, and two fixtures that differ only in `prelude`
  IO.FS.writeFile (dir / "F1.lean") "module\nprelude\npublic import Init\npublic meta import Init\npublic def f1 : Nat := 1\n"
  IO.FS.writeFile (dir / "F2.lean") "module\npublic def f2 : Nat := 2\n"
  lean dir #["-o", "F1.olean", "F1.lean"]
  lean dir #["-o", "F2.olean", "F2.lean"]
  let mut rows := #[]
  for (m, file) in #[(`Init.Prelude, src / "Init" / "Prelude.lean"), (`Init.Core, src / "Init" / "Core.lean"),
      (`Lean.Environment, src / "Lean" / "Environment.lean"), (`LakeMain, src / "lake" / "LakeMain.lean")] do
    rows := rows.push (m, file, ← copyParts lib dir m)
  rows := rows ++ #[(`F1, dir / "F1.lean", dir / "F1"), (`F2, dir / "F2.lean", dir / "F2")]
  readBack dir rows
  for (m, _, base) in rows do
    let c ← record base
    let mut bound := true
    for (part, h) in c.outputs do
      bound := bound && h == sha256 (← IO.FS.readBinFile ⟨base.toString ++ "." ++ part⟩)
    IO.println s!"{m}: {if c.provenance == .reconstructed then "reconstructed" else "compiled"}, module {c.isModule}, \
      prelude {c.isPrelude}, sealedInternals {c.sealedInternals}, seal names {c.sealedReaders.size}, \
      complete {c.complete}, views {c.moduleDigest.map (·.1.label)}, parts {c.outputs.map (·.1)}, bound {bound}, \
      constants {decide (c.consts.size > 0)}, no byCommand {c.byCommand.isEmpty}"
  let f1 ← record (dir / "F1")
  let f2 ← record (dir / "F2")
  IO.println s!"F1 and F2 import alike: {f1.imports == f2.imports}"
  -- the self-check over Init.Prelude's record
  IO.FS.writeFile (dir / "B.lean") mainSrc
  lean dir #["-o", "B.olean", s!"--qtrace=B.qtrace", s!"--qtrace-identity={String.mk (List.replicate 64 '0')}",
    "B.lean"]
  let t ← IO.ofExcept <| Trace.decode? (← IO.FS.readBinFile (dir / "B.qtrace"))
  IO.println s!"B's trace flags: {t.flags.map fun (f, d) => s!"{f.label} {d}"}"
  let imports := #[{ module := `Init.Prelude : Import }]
  let ok ← selfCheck dir t imports
  IO.println s!"self-check over the record: compared {ok.checked}, misses {ok.misses.size}"
  for (q, recorded, now) in ok.misses[:5] do IO.println s!"  {q}: recorded {recorded.text}, computed {now.text}"
  -- planted: Init.Prelude read back with its exported part where its private part belongs
  let bad := dir / "swapped"
  let base ← copyParts lib bad `Init.Prelude (privateFrom := "olean")
  readBack bad #[(`Init.Prelude, src / "Init" / "Prelude.lean", base)]
  let planted ← selfCheck bad t imports
  IO.println s!"self-check over the swapped record finds a miss: {decide (planted.misses.size > 0)}"
  -- planted: Init.Prelude read back with Init.Core's IR parts as a stale IR part
  let stale := dir / "staleir"
  let base ← copyParts lib stale `Init.Prelude (irOf := `Init.Core)
  readBack stale #[(`Init.Prelude, src / "Init" / "Prelude.lean", base)]
  let planted ← selfCheck stale t imports
  IO.println s!"self-check over the record with a stale IR part finds a miss: {decide (planted.misses.size > 0)}"
