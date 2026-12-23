/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Init.System.IO

/-! # The load's record of its own reads

Each place where Lake's load reads a file, probes a path or queries a `git` repository tells
`noteLoad` what it reads, at the moment it reads it. Only the resident Lake process sets
`loadObserver` (`Lake.Resident.Server.runBuild`); elsewhere a note costs one read of the ref.
-/

open System Lean

namespace Lake

/-- What the load reads, or a mark on the load, as a site tells it to `noteLoad`. -/
public inductive LoadRead where
  /-- The load is about to read the file at `path`, which may not exist. -/
  | read (path : FilePath)
  /-- The load found whether `path` exists. -/
  | probe (path : FilePath) (found : Bool)
  /-- The load resolved `path` to its real path (`resolvePath?`), `none` where it does not exist. -/
  | realPath (path : FilePath) (real? : Option FilePath)
  /-- The repository `repo`, as the load leaves it, answers `git <args>` with `answer` (`GitRepo.captureGit?`). -/
  | gitOut (name : String) (repo : FilePath) (args : Array String) (answer : Option String)
  /-- The repository `repo`, as the load leaves it, answers `git <args>` with the exit status `ok`
  (`GitRepo.testGit`). -/
  | gitTest (name : String) (repo : FilePath) (args : Array String) (ok : Bool)
  /-- The load wrote or made `path`: its state now replaces what the load noted of it before. -/
  | wrote (path : FilePath)
  /-- An import of a lakefile's environment is about to read its modules. -/
  | importStart
  /-- That import read `modules`, those of its modules outside `Init`, `Std`, `Lean` and `Lake`, and the files
  `files`, each with the size that it read. -/
  | imported (modules : Array Name) (files : Array (FilePath × Nat))
  /-- The load updates the dependencies, which applies neither the package overrides file `overridesFile` nor the
  `packagesEntries` entries of the `--packages` files. -/
  | updatePath (overridesFile : FilePath) (packagesEntries : Nat)
  /-- The load fetched the package `name` at `rev`, which is no commit id, so that each fresh load fetches it again. -/
  | movingRev (name : String) (rev : String)

/-- Where the resident process records the load's reads; `none` outside its loads. A plain `initialize`, unlike Lake's
`builtin_initialize` refs, also runs in the interpreter where initializers are enabled, which a test that runs the load
there needs (`residentWatch`'s `Place.lean`). -/
public initialize loadObserver : IO.Ref (Option (LoadRead → BaseIO Unit)) ← IO.mkRef none

/-- Tells the load's recorder what `mk` describes, where one is armed. -/
@[inline] public def noteLoad (mk : Unit → LoadRead) : BaseIO Unit := do
  if let some observe ← loadObserver.get then observe (mk ())

end Lake
