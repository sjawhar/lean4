import Lake
/-! Config records (`Lake.UsagePlan.ConfigRecord`, `lake usage-config`): a record reads back as it was written, every
object of it must have exactly its fields, and the record's resolver gives a module to the first package with a library
making it buildable, and to the last such library in it, as Lake's `Workspace.findModule?` does. -/
open Lean Lake Lake.UsagePlan

def lib (name : Name) (globs : Array Glob) (opts : LeanOptions := {}) : ConfigLibrary :=
  {name, srcDir := ".", roots := #[name], globs, precompileModules := false, precompileImports := false,
    shouldPrecompile := false, dynlibs := #[], plugins := #[], moreLinkLibs := #[],
    libName := name.toString, isPlugin := true, buildType := "release", leanOptions := opts,
    serverOptions := opts, leanArgs := #[], weakLeanArgs := #["-Dx=1"]}

def rec0 : ConfigRecord := {
  platform := "x86_64-unknown-linux-gnu", toolchain := "0123", lakeOptions := ({} : NameMap String).insert `k "v"
  inputs := #[{path := "lakefile.lean", sha256 := "ab"}]
  packages := #[
    {name := `root, id? := none, dir := "", externLibs := #[], libraries := #[
      lib `A #[.andSubmodules `A], lib `B #[.one `A.Shadow], lib `C #[.submodules `C]]},
    {name := `dep, id? := some "dep", dir := "dep", externLibs := #[`ffi], libraries := #[lib `A #[.andSubmodules `A]]}]
}

def roundTrips (r : ConfigRecord) : Bool :=
  match ConfigRecord.ofJson? r.toJson with
  | .ok r' => r'.toJson == r.toJson
  | .error _ => false

def ownerOf (r : ConfigRecord) (m : Name) : Option (Name × Name) :=
  (r.findModule? m).map fun (p, l) => (p.name, l.name)

-- the record reads back, every field included
#guard roundTrips rec0
-- the resolver: the later library takes a module from an earlier one; the first package wins
#guard ownerOf rec0 `A.Shadow == some (`root, `B)
#guard ownerOf rec0 `A.Foo == some (`root, `A)
#guard ownerOf rec0 `C == none
#guard ownerOf rec0 `C.X == some (`root, `C)
#guard (rec0.findModules `A.Foo).map (fun (p, l) => (p.name, l.name)) == #[(`root, `A), (`dep, `A)]
-- the resolver's rule (`isBuildable`, which `LeanLibConfig.isBuildableModule` calls)
#guard isBuildable #[`A] #[.andSubmodules `A] `A.Foo
#guard !isBuildable #[`A] #[.submodules `A] `A
#guard isBuildable #[`A] #[.one `A] `A.Foo

-- every object must have exactly its fields
def setIn (j : Json) (path : List String) (f : Json → Json) : Json :=
  match path with
  | [] => f j
  | k :: ks => j.setObjVal! k (setIn (j.getObjValD k) ks f)

def withLib (f : Json → Json) : Json :=
  rec0.toJson.setObjVal! "packages" <| match rec0.toJson.getObjValD "packages" with
    | .arr ps => .arr (ps.modify 0 fun p => p.setObjVal! "libraries" <| match p.getObjValD "libraries" with
      | .arr ls => .arr (ls.modify 0 f)
      | j => j)
    | j => j

def refused (j : Json) : Bool := (ConfigRecord.ofJson? j).toOption.isNone

#guard !refused (withLib id)
#guard refused (withLib (·.setObjVal! "extra" (toJson (1 : Nat))))
#guard refused (withLib fun _ => Json.mkObj [("name", nameToJson `A)])
#guard refused (withLib (·.setObjVal! "globs" (Json.arr #[Json.mkObj [("kind", Json.str "every"), ("module", nameToJson `A)]])))
#guard refused (withLib (·.setObjVal! "roots" (Json.arr #[toJson "A.B"])))
#guard refused (rec0.toJson.setObjVal! "version" (toJson (2 : Nat)))
#guard refused (rec0.toJson.setObjVal! "kind" (toJson "HeaderRecord"))
#guard refused (setIn rec0.toJson ["extra"] fun _ => toJson true)
