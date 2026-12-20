import Lake.Build.UsageCutoff
/-!
A record of an importee's read holds its binding, its files with their packs and its `.usage` path as computed from
its read when it is made, and a `module` file's artifact record pairs each of its paths with its stamp and no pack.
-/
open Lake Lean.ModuleUsage

def check (ok : Bool) (what : String) : IO Unit :=
  unless ok do throw <| IO.userError s!"failed: {what}"

#eval show IO Unit from do
  let imp : UsageImport := {
    moduleDigest := default
    closure := default
    importedClosures := #[]
    own := {}
    providesDigest := default
    provides := (#[], #[])
    indirect := #[]
    providedIds := .mk fun _ => #[]
    indirectIds := .mk fun _ => #[]
    kernelLows := .mk fun _ => #[]
    specKeys := #[]
    sealedReads := #[]
    sealedReadsComplete := true
  }
  let oleanStamp : FileStamp := { (default : FileStamp) with ino := 2 }
  let f ← ImportFact.make "hashed.olean" false "hashed.usekey" default (some (some default, imp))
    (some (oleanStamp, default))
  check (match f.binding with | some (some _) => true | _ => false) "a read of a key that records the .olean binds"
  let g ← ImportFact.make "plain.olean" false "plain.usekey" default (some (some default, imp)) none
  check (match g.binding with | none => true | _ => false) "a read of a key needs the .olean's hash"
  let h ← ImportFact.make "other.olean" false "other.usekey" default (some (some ⟨1, 1⟩, imp))
    (some (oleanStamp, default))
  check (match h.binding with | some none => true | _ => false) "a key that records another .olean binds nothing"
  check (f.files.map (·.path.toString) == #["hashed.usekey", "hashed.olean"] && f.files[1]!.stamp == oleanStamp)
    "a record's files are its sidecar and its hashed .olean, each with its stamp"
  check (g.files.map (·.path.toString) == #["plain.usekey"]) "a record that did not hash its .olean has its sidecar alone"
  check (f.files.map (·.pack?.map (·.toString)) == #[some "hashed.usepack", none])
    "a record has its sidecar's pack, and no pack for its .olean, when it is made"
  check (f.usageFile.toString == "hashed.usage") "a record's .usage is its .olean's"
  let a : ArtsFact := {
    paths := #["p.olean", "p.olean.server"]
    stamps := #[oleanStamp, default]
    digests := #[default, default]
    observed := ← ObservedAt.new
  }
  check (a.files.map (·.path.toString) == #["p.olean", "p.olean.server"] && a.files[0]!.stamp == oleanStamp &&
    a.files[1]!.stamp == default) "an artifact record's files pair its paths with their stamps"
  check (a.files.all (·.pack?.isNone)) "an artifact record's paths are not usage-cutoff records"
  IO.println "ok"
