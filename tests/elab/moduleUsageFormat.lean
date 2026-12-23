import Lean
/-! Each `ModuleUsage.usageVersion` names exactly one `.usage` format: the fields `writeUsage` writes at the current
version must be the ones this table records for it, and no two versions in the table share a field set, except a
version that `meaningOnly` lists with the reason its records mean something else. A change to the fields must bump
the version and add a row, so that two toolchains that write different formats never read each other's sidecars as
their own. -/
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
  (15, ["closure", "digested", "extDecls", "extInsts", "extMods", "extScopes", "extra", "found", "foundAll",
    "headerDigest", "importedClosures", "importedDigests", "indirect", "moduleDigest", "noskip", "own", "ownTheorems", "provides", "providesDigest",
    "readDecls", "readHeaders", "readInstances", "readModules", "readScopes", "readStates", "resolvedAll", "resolvedDigest",
    "specKeys", "specLookups", "used", "version"]),
  (20, ["closure", "digested", "extDecls", "extInsts", "extMods", "extScopes", "extra", "found", "foundAll",
    "headerDigest", "importedClosures", "importedDigests", "indirect", "moduleDigest", "noskip", "own", "ownTheorems", "provides", "providesDigest",
    "readDecls", "readHeaders", "readInstances", "readModules", "readScopes", "readStates", "resolvedAll", "resolvedDigest",
    "specKeys", "specLookups", "used", "version"]),
  (21, ["closure", "digested", "extDecls", "extInsts", "extMods", "extScopes", "extra", "found", "foundAll",
    "headerDigest", "importedClosures", "importedDigests", "indirect", "moduleDigest", "noskip", "own", "ownTheorems", "provides", "providesDigest",
    "readDecls", "readHeaders", "readInstances", "readModules", "readScopes", "readStates", "resolvedAll", "resolvedDigest",
    "sealedReads", "sealedReadsComplete", "specKeys", "specLookups", "used", "version"]),
  -- 21's fields and a `module` file's (the module-file branch wrote them as 22, which no integrated toolchain writes); a
  -- `module` file's `.usage` also holds `exported`, its view for importers that load its exported level
  (23, ["closure", "closureFlat", "digested", "digestedE", "extDecls", "extInsts", "extMods", "extScopes", "extra",
    "found", "foundAll", "foundE", "headerDigest", "importedClosures", "importedDigests", "imports", "indirect",
    "moduleDigest", "noskip", "own", "ownTheorems", "provides", "providesDigest", "readDecls", "readDeclsE",
    "readHeaders", "readHeadersE", "readInstances", "readModules", "readModulesE", "readScopes", "readStates",
    "resolvedAll", "resolvedDigest", "sealedReads", "sealedReadsComplete", "specKeys", "specLookups", "table",
    "used", "usedE", "version"]),
  (30, ["closure", "closureFlat", "digested", "digestedE", "extDecls", "extInsts", "extMods", "extScopes", "extra",
    "extraUses", "found", "foundAll", "foundE", "headerDigest", "importedClosures", "importedDigests", "imports",
    "indirect", "moduleDigest", "noskip", "own", "ownTheorems", "provides", "providesDigest", "readDecls", "readDeclsE",
    "readHeaders", "readHeadersE", "readInstances", "readModules", "readModulesE", "readScopes", "readStates",
    "resolvedAll", "resolvedDigest", "sealedReads", "sealedReadsComplete", "specKeys", "specLookups", "table",
    "treeWhole", "uncovered", "used", "usedE", "version", "wholeConstructs"]),
  (31, ["closure", "closureFlat", "closureParts", "digested", "digestedE", "extDecls", "extInsts", "extMods",
    "extScopes", "extra", "extraUses", "found", "foundAll", "foundE", "headerDigest", "importedClosureParts",
    "importedClosures", "importedDigests", "imports", "indirect", "moduleDigest", "noskip", "own", "ownParts",
    "ownTheorems", "provides", "providesDigest", "readDecls", "readDeclsE", "readHeaders", "readHeadersE",
    "readInstances", "readModules", "readModulesE", "readScopes", "readStates", "resolvedAll", "resolvedDigest",
    "sealedReads", "sealedReadsComplete", "specKeys", "specLookups", "table", "treeWhole", "uncovered", "used",
    "usedBodyReads", "usedBodyRecorders", "usedE", "usedParts", "version", "wholeConstructs"]),
  (32, ["closure", "closureFlat", "closureParts", "digested", "digestedE", "extDecls", "extInsts", "extMods",
    "extScopes", "extTrees", "extra", "extraUses", "found", "foundAll", "foundE", "headerDigest", "importedClosureParts",
    "importedClosures", "importedDigests", "imports", "indirect", "moduleDigest", "noskip", "own", "ownParts",
    "ownTheorems", "provides", "providesDigest", "readDecls", "readDeclsE", "readHeaders", "readHeadersE",
    "readInstances", "readModules", "readModulesE", "readScopes", "readStates", "readTrees", "resolvedAll",
    "resolvedDigest", "sealedReads", "sealedReadsComplete", "specKeys", "specLookups", "table", "treeQueries",
    "treeWhole", "uncovered", "used", "usedBodyReads", "usedBodyRecorders", "usedE", "usedParts", "version",
    "wholeConstructs"]),
  -- 32's fields and `recorderHeapFailure`: why a compile whose recorder heap was not reserved recorded no reads
  (33, ["closure", "closureFlat", "closureParts", "digested", "digestedE", "extDecls", "extInsts", "extMods",
    "extScopes", "extTrees", "extra", "extraUses", "found", "foundAll", "foundE", "headerDigest", "importedClosureParts",
    "importedClosures", "importedDigests", "imports", "indirect", "moduleDigest", "noskip", "own", "ownParts",
    "ownTheorems", "provides", "providesDigest", "readDecls", "readDeclsE", "readHeaders", "readHeadersE",
    "readInstances", "readModules", "readModulesE", "readScopes", "readStates", "readTrees", "recorderHeapFailure",
    "resolvedAll", "resolvedDigest", "sealedReads", "sealedReadsComplete", "specKeys", "specLookups", "table",
    "treeQueries", "treeWhole", "uncovered", "used", "usedBodyReads", "usedBodyRecorders", "usedE", "usedParts",
    "version", "wholeConstructs"]),
  -- 33's fields and `librarySimprocs`: each simproc of a library that ran in a keyed simp call, with its module
  (34, ["closure", "closureFlat", "closureParts", "digested", "digestedE", "extDecls", "extInsts", "extMods",
    "extScopes", "extTrees", "extra", "extraUses", "found", "foundAll", "foundE", "headerDigest", "importedClosureParts",
    "importedClosures", "importedDigests", "imports", "indirect", "librarySimprocs", "moduleDigest", "noskip", "own",
    "ownParts", "ownTheorems", "provides", "providesDigest", "readDecls", "readDeclsE", "readHeaders", "readHeadersE",
    "readInstances", "readModules", "readModulesE", "readScopes", "readStates", "readTrees", "recorderHeapFailure",
    "resolvedAll", "resolvedDigest", "sealedReads", "sealedReadsComplete", "specKeys", "specLookups", "table",
    "treeQueries", "treeWhole", "uncovered", "used", "usedBodyReads", "usedBodyRecorders", "usedE", "usedParts",
    "version", "wholeConstructs"]),
  -- 34's fields without `importedClosureParts`: Lake folds each direct import's closure parts from its own record
  (35, ["closure", "closureFlat", "closureParts", "digested", "digestedE", "extDecls", "extInsts", "extMods",
    "extScopes", "extTrees", "extra", "extraUses", "found", "foundAll", "foundE", "headerDigest", "importedClosures",
    "importedDigests", "imports", "indirect", "librarySimprocs", "moduleDigest", "noskip", "own", "ownParts",
    "ownTheorems", "provides", "providesDigest", "readDecls", "readDeclsE", "readHeaders", "readHeadersE",
    "readInstances", "readModules", "readModulesE", "readScopes", "readStates", "readTrees", "recorderHeapFailure",
    "resolvedAll", "resolvedDigest", "sealedReads", "sealedReadsComplete", "specKeys", "specLookups", "table",
    "treeQueries", "treeWhole", "uncovered", "used", "usedBodyReads", "usedBodyRecorders", "usedE", "usedParts",
    "version", "wholeConstructs"]),
  -- 35's fields without `librarySimprocs` (LINUX-4034's seal drops the cause `library-simproc`)
  (36, ["closure", "closureFlat", "closureParts", "digested", "digestedE", "extDecls", "extInsts", "extMods",
    "extScopes", "extTrees", "extra", "extraUses", "found", "foundAll", "foundE", "headerDigest", "importedClosures",
    "importedDigests", "imports", "indirect", "moduleDigest", "noskip", "own", "ownParts", "ownTheorems", "provides",
    "providesDigest", "readDecls", "readDeclsE", "readHeaders", "readHeadersE", "readInstances", "readModules",
    "readModulesE", "readScopes", "readStates", "readTrees", "recorderHeapFailure", "resolvedAll", "resolvedDigest",
    "sealedReads", "sealedReadsComplete", "specKeys", "specLookups", "table", "treeQueries", "treeWhole", "uncovered",
    "used", "usedBodyReads", "usedBodyRecorders", "usedE", "usedParts", "version", "wholeConstructs"]),
  -- 36's fields; each `readTrees` row also holds what names a change of its selection digest (LINUX-4034)
  (37, ["closure", "closureFlat", "closureParts", "digested", "digestedE", "extDecls", "extInsts", "extMods",
    "extScopes", "extTrees", "extra", "extraUses", "found", "foundAll", "foundE", "headerDigest", "importedClosures",
    "importedDigests", "imports", "indirect", "moduleDigest", "noskip", "own", "ownParts", "ownTheorems", "provides",
    "providesDigest", "readDecls", "readDeclsE", "readHeaders", "readHeadersE", "readInstances", "readModules",
    "readModulesE", "readScopes", "readStates", "readTrees", "recorderHeapFailure", "resolvedAll", "resolvedDigest",
    "sealedReads", "sealedReadsComplete", "specKeys", "specLookups", "table", "treeQueries", "treeWhole", "uncovered",
    "used", "usedBodyReads", "usedBodyRecorders", "usedE", "usedParts", "version", "wholeConstructs"]),
  -- 37's fields; a visited node's class in a `readTrees` digest follows from the closure's entries alone (LINUX-4034)
  (38, ["closure", "closureFlat", "closureParts", "digested", "digestedE", "extDecls", "extInsts", "extMods",
    "extScopes", "extTrees", "extra", "extraUses", "found", "foundAll", "foundE", "headerDigest", "importedClosures",
    "importedDigests", "imports", "indirect", "moduleDigest", "noskip", "own", "ownParts", "ownTheorems", "provides",
    "providesDigest", "readDecls", "readDeclsE", "readHeaders", "readHeadersE", "readInstances", "readModules",
    "readModulesE", "readScopes", "readStates", "readTrees", "recorderHeapFailure", "resolvedAll", "resolvedDigest",
    "sealedReads", "sealedReadsComplete", "specKeys", "specLookups", "table", "treeQueries", "treeWhole", "uncovered",
    "used", "usedBodyReads", "usedBodyRecorders", "usedE", "usedParts", "version", "wholeConstructs"])]

/-- Versions whose fields are an earlier version's, each with why it has a number of its own. -/
def meaningOnly : List (Nat × String) := [
  (20, "15's fields and records; a number of its own for the joined code, whose Lake members change files the usage member changes"),
  (37, "36's fields; each readTrees row also holds its selection digest's parts (selected, selParts, visitParts)"),
  (38, "37's fields; a visited node's class in a readTrees digest follows from the closure's entries alone")]

#eval show IO Unit from IO.FS.withTempDir fun dir => do
  IO.FS.writeFile (dir / "A.lean") "def a := 1\n"
  let out ← IO.Process.output
    { cmd := "lean", args := #[s!"--root={dir}", "-o", "A.olean", "--usage=A.usage", "A.lean"], cwd := dir }
  unless out.exitCode = 0 do
    throw <| IO.userError s!"lean failed ({out.exitCode}):\n{out.stdout}\n{out.stderr}"
  let j ← IO.ofExcept <| Json.parse (← IO.FS.readFile (dir / "A.usage"))
  let kvs ← IO.ofExcept j.getObj?
  let fields := (kvs.foldl (fun acc k _ => acc.push k) #[]).qsort (· < ·) |>.toList
  let v := ModuleUsage.usageVersion
  let written := (j.getObjValAs? Nat "version").toOption == some v
  let tableMatch := formats.lookup v == some fields
  let sets := (formats.filter fun (v, _) => (meaningOnly.lookup v).isNone).map (·.2)
  let distinctVersions := (formats.map (·.1)).eraseDups.length == formats.length
  let distinctSets := sets.eraseDups.length == sets.length &&
    meaningOnly.all fun (v, _) => (formats.lookup v).any fun fs => formats.any fun (w, gs) => w < v && gs == fs
  IO.println s!"version {v} written {written}"
  IO.println s!"fields match the table: {tableMatch}"
  IO.println s!"versions distinct: {distinctVersions} field sets distinct: {distinctSets}"
