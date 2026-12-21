import Lake.Build.UsageCutoff
/-!
A record of an importee's read holds its binding, its files with their packs and its `.usage` path as computed from
its read when it is made, and a `module` file's artifact record pairs each of its paths with its stamp and no pack.
A read binds only when each file its view's key records has the recorded hash: the `.olean`, and for the private view
of a `module` file its `.olean.server` and `.olean.private` too.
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
    imports := default
    table := default
  }
  let oleanStamp : FileStamp := { (default : FileStamp) with ino := 2 }
  let f ← ImportFact.make "hashed.olean" .plain "hashed.usekey" default (some (#[("hashed.olean", default)], imp))
    #[("hashed.olean", oleanStamp, default)]
  check (match f.binding with | some (some _) => true | _ => false) "a read of a key that records the .olean binds"
  let g ← ImportFact.make "plain.olean" .plain "plain.usekey" default (some (#[("plain.olean", default)], imp)) #[]
  check (match g.binding with | none => true | _ => false) "a read of a key needs the .olean's hash"
  let h ← ImportFact.make "other.olean" .plain "other.usekey" default (some (#[("other.olean", ⟨1, 1⟩)], imp))
    #[("other.olean", oleanStamp, default)]
  check (match h.binding with | some none => true | _ => false) "a key that records another .olean binds nothing"
  check (f.files.map (·.path.toString) == #["hashed.usekey", "hashed.olean"] && f.files[1]!.stamp == oleanStamp)
    "a record's files are its sidecar and its hashed .olean, each with its stamp"
  check (g.files.map (·.path.toString) == #["plain.usekey"]) "a record that did not hash its .olean has its sidecar alone"
  check (f.files.map (·.pack?.map (·.toString)) == #[some "hashed.usepack", none])
    "a record has its sidecar's pack, and no pack for its .olean, when it is made"
  check (f.usageFile.toString == "hashed.usage") "a record's .usage is its .olean's"
  -- the private view of a `module` file binds to all three parts
  let parts : KeyBinding := #[("m.olean", default), ("m.olean.server", default), ("m.olean.private", default)]
  let p ← ImportFact.make "m.olean" .private "m.usekey" default (some (parts, imp))
    #[("m.olean", oleanStamp, default), ("m.olean.server", default, default), ("m.olean.private", default, default)]
  check (match p.binding with | some (some _) => true | _ => false) "a private read whose three parts match binds"
  let q ← ImportFact.make "m.olean" .private "m.usekey" default (some (parts, imp))
    #[("m.olean", oleanStamp, default), ("m.olean.server", default, default), ("m.olean.private", default, ⟨1, 1⟩)]
  check (match q.binding with | some none => true | _ => false)
    "a private read whose .olean.private has other bytes binds nothing"
  let r ← ImportFact.make "m.olean" .private "m.usekey" default (some (parts, imp)) #[("m.olean", oleanStamp, default)]
  check (match r.binding with | none => true | _ => false) "a private read needs the hashes of all three parts"
  check (p.files.size == 4) "a private read's record has its sidecar and its three parts"
  check (p.usageFile.toString != f.usageFile.toString && p.usageFile.toString == "m.usage.private")
    "the private view of a module has its own view path"
  check (ImportFact.key `M .private != ImportFact.key `M .exported && ImportFact.key `M .exported == `M)
    "the records of a module's two views are kept apart"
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
