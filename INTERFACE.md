# `lake usage-imports`: an import minimizer from usage-cutoff records

Revision 4, 2026-12-21.

Changes:

- Revision 4: a manifest entry's `keep` pins imports, each with a reason; the report lists them under `pinned`.
- Revision 3: `analyze --report-only`, which exits 0 for findings as for clean, and writes the same report.
- Revision 2: `project` binds each module to its compile's `DIGESTS` file (`digests`, a path), or to the two digest
  strings; `moduleDigest` is optional. The read-sets file is the compact per-chunk bindings file, and the analysis
  manifest carries no digests. The manifest's `imports` are the effective imports of `lean --deps-json`, `Init`
  entries included, as `{module, all, public, meta}` objects, with `isModule` per module; `prelude` is gone. `Init`
  entries are never proposed for removal or addition. An analyzed module-system file gets an `unsupported` row and
  makes the report `invalid`. Reach is Lean's for a legacy importer (section Reach). An incomplete record is projected
  and marked, and `analyze` refuses it where its reads decide anything. Rows have a `status`.
- Revision 1: the first interface.

`lake usage-imports` proposes, for each module of a given population, the imports it can drop and the imports that
replace them, from the `.usage` and `.resolved` records that Lean writes when the usage cutoff is on. It reads no
`.olean` of the analyzed tree and runs no build. It has two steps:

- `lake usage-imports project --manifest <chunk.json> [--out <readsets.json>]` turns the records of one chunk of modules
  into a read-sets file: per module, the compact set of what it read and the digests that bind it to its compile. Its
  output depends only on that chunk's records and manifest, so a build caches it per chunk.
- `lake usage-imports analyze --manifest <manifest.json> --readsets <readsets.json> [--readsets <file> ...]
  [--out <report.json>] [--report-only]` runs one analysis over all read sets and the header graph, and writes the
  report.

Without `--out`, the output goes to standard output.

Every name in every file is a JSON array of its components, root first, each a string or a number
(`Lean.ModuleUsage.nameToJson`, `Lake.SidecarName`): `["MachCSL", "Foo", "Bar"]`. Never a dotted or `«»`-escaped
string. Every path is used as given (relative paths resolve against the working directory).

## Exit codes

| Command | 0 | 1 | 2 |
|---|---|---|---|
| `project` | every module of the chunk projected | (never) | missing, invalid or stale evidence, or a bad manifest or argument |
| `analyze` | every analyzed module is clean | findings: some module has a removal or an addition | missing, invalid, stale or incomplete evidence, an analyzed module-system file, or a bad manifest or argument |
| `analyze --report-only` | clean, or findings | (never) | as `analyze` |

Any error of the command itself (an unreadable file, a malformed manifest, an unknown option) also exits 2, never 1.
`--report-only` changes only the exit status: it is the same analysis, and it writes the same report, byte for byte,
whose `status` says clean, findings or invalid. A build that discards the outputs of an action that exits 1 runs it to
keep the proposed edits; enforcement runs `analyze` without it.

## `project`

### Input: the chunk manifest

```json
{"version": 1,
 "modules": [
  {"name": ["MachCSL", "Foo"],
   "usage": "buck-out/.../MachCSL/Foo.usage",
   "resolved": "buck-out/.../MachCSL/Foo.resolved",
   "digests": "buck-out/.../MachCSL/Foo.digests.json"}]}
```

- `usage`, `resolved`: the module's records, as Lean wrote them beside its `.olean` (`--usage`). Where a Lake pack
  (`.usepack`) is beside them, it is read as Lake reads it (`Lake.UsagePack.readSidecar`).
- `digests`: the path of the compile's `DIGESTS` JSON object (machcsl-riscv `rules/lean/tools/lean_usage_messages.py`),
  whose `usage` and `resolved` entries are the digests of the two records, as its `file_digest` writes them: the
  SHA-256 of the file's bytes in 64 lowercase hex digits, a colon, and its size in bytes in decimal. `project` hashes
  the bytes it reads the same way and refuses a mismatch, so the records it projects are the ones that compile wrote.
  In place of `digests`, a row may give the two strings itself, as `usageDigest` and `resolvedDigest`; a row gives one
  form or the other.
- `moduleDigest` (optional, for callers that have it, such as a Lake tree): the `.usage` field `moduleDigest`,
  `Lean.ModuleUsage.moduleDigestOf own` (src/Lean/Util/ModuleUsage.lean:263, written at :1650), the digest of the
  payload that `setLocalDigests` (:849) stores in the `.olean`, which an importer reads back as
  `State.importedModuleDigest?` (:268). Given, it must match.

### What `project` refuses (exit 2, with an `errors` row per module)

- no `.usage` (the module was compiled with the cutoff off), no `.resolved`, or no `DIGESTS` with both entries;
- a record whose bytes do not have the digest that `DIGESTS` (or the row) gives, or a `.usage` whose `moduleDigest` is
  not the given one: a stale record;
- a `.usage` that does not parse, or whose `version` is not this toolchain's `Lean.ModuleUsage.usageVersion` (21);
- a `.resolved` whose bytes do not have the digest the `.usage` records (`resolvedDigest`), or that does not decode.

An incomplete record is projected, marked (`complete`); `analyze` refuses it where its reads decide anything.

### Output: the read-sets file

The read-sets file is the compact bindings file of its chunk: for each module, the digests that bind its read set to
the records of its compile, and the read set itself. `analyze` takes the bindings from it and needs no `DIGESTS`.

```json
{"version": 1,
 "modules": [
  {"name": ["MachCSL", "Foo"],
   "usageDigest": "<sha256>:<size>", "resolvedDigest": "<sha256>:<size>",
   "moduleDigest": "0123456789abcdef0123456789abcdef",
   "complete": true, "incomplete": null,
   "imports": [["MachCSL", "Bar"]],
   "closure": {"count": 412, "digest": "…"},
   "reads": [["MachCSL", "Bar"], ["Batteries", "Data", "List"]],
   "readAll": false,
   "states": [["Lean", "Parser", "parserExtension"]],
   "scopes": [[["Lean", "Meta", "simpExtension"], ["MachCSL"]]],
   "classes": [["Inhabited"]],
   "provides": {"states": [], "scopes": [], "classes": []}}],
 "errors": []}
```

- `usageDigest`, `resolvedDigest`: the digests of the records projected; `moduleDigest`: the `.usage`'s.
- `complete`: false, with the reason in `incomplete`, when the record may miss a read: `noskip` set,
  `sealedReadsComplete` false, or a `sealedReads` entry (reads past the seal, which no record covers).
- `imports`: the direct imports whose `.olean` carried digests and that are not `module` files, as the compile saw
  them (the `.usage`'s `importedClosures`).
- `closure`: the number of imported modules whose `.olean` carried digests when the module compiled (`digested`), and
  the digest (32 hex digits, `Lean.ModuleUsage.Digest`) of their names in `Name.quickLt` order (`Enc.array`,
  `Enc.name`).
- `reads`: the modules the compile read by name: `used`, `found`, `readDecls`, `readModules`, `readHeaders`, `extra`,
  and every module of the `.resolved` groups (names whose defining module the compile looked up).
- `readAll`: the compile read every module (`foundAll`, or `resolvedAll`).
- `states`, `scopes`, `classes`: keyed reads of the whole state of an extension (`readStates`), of one namespace's
  scoped entries (`readScopes`), and of one class's instances (`readInstances`). `analyze` resolves each to the modules
  of the closure that provide entries for that key.
- `provides`: the keys this module provides entries for (its own `extMods`, `extScopes`, `extInsts`).

## `analyze`

### Input: the manifest

```json
{"version": 1,
 "modules": [
  {"name": ["MachCSL", "Foo"], "kind": "module", "isModule": false, "analyze": true,
   "imports": [
    {"module": ["Init"], "all": false, "public": true, "meta": false},
    {"module": ["Init"], "all": false, "public": true, "meta": true},
    {"module": ["MachCSL", "Bar"], "all": false, "public": true, "meta": false},
    {"module": ["Std", "Data", "HashMap"], "all": false, "public": true, "meta": false},
    {"module": ["MachCSL", "Draft"], "all": false, "public": true, "meta": false}],
   "keep": [{"module": ["MachCSL", "Draft"], "reason": "an umbrella that gathers proofs"}]},
  {"name": ["Std", "Data", "HashMap"], "kind": "toolchain"}]}
```

- One `module` entry per non-toolchain module of the import closure of the analyzed population, analyzed or not:
  `isModule` and the effective imports exactly as `lean --deps-json` gives them, implicit `Init` entries included, each
  `{module, all, public, meta}` as Buck's `LeanModule` keeps it. A name may appear in more than one entry. `analyze:
  true` selects the repo-owned population; the other entries give the graph and the reads of downstream consumers.
- Every module that imports an analyzed module must be in the manifest: its reads constrain the analyzed module.
- `keep` (optional): imports the module must keep, each `{module, reason}`, as Shake's `shake: keep`: a generated
  module whose imports are the theorems CI selects, or an umbrella that gathers proofs. `analyze` never proposes
  removing or replacing a kept import, and the module's other imports are still analyzed. A kept import is reach as
  any other: for the module's other imports, and for its downstream consumers. A `keep` naming a module that is not
  among the module's effective imports is bad evidence (exit 2).
- `toolchain` entries are optional and hold a name only. A toolchain module has no `.usage` and no read set; `analyze`
  reads its imports from its `.olean` in the sysroot of the Lake it runs under (`<sysroot>/lib/lean`). An import that
  is neither in the manifest nor in that sysroot is bad evidence (exit 2).
- Every `module` entry needs exactly one read set, from any of the `--readsets` files. The analysis manifest carries no
  digests: each read set brings its binding.

### Reach

Every module whose imports `analyze` may change is a legacy file (`isModule: false`), and so is every module that
imports one: a module-system file cannot import a legacy one (src/Lean/Environment.lean:3140-3144). A legacy file's
compile imports at the private level (src/Lean/Elab/Import.lean:150-156), and at that level Lean loads every module
that any import reaches, through every kind of import of every module on the way, `public` or not, `meta` or not,
`all` or not (src/Lean/Environment.lean:3146-3147; `importAll` is true for every import at :3207, so `needsData` is
true at :3205). So the reach of a legacy module is the transitive closure of the import entries, whatever their flags,
module-system dependencies included: a module-system dependency's private `import` re-exports to a legacy importer as
its `public import` does.

### What `analyze` refuses (exit 2)

- a `module` entry with no read set, or two; a read-sets file with any `errors` row;
- a read set whose `imports` are not all among the manifest's imports of that module, or, for a legacy module, whose
  `closure` count or digest is not that of the `module` entries of the manifest's closure: the record was made against
  another header graph;
- a read set that is not `complete`, of an analyzed module or of a module that imports one;
- a read of a module outside the module's closure; an import that resolves nowhere; an import cycle; a `keep` that is
  not an import of its module;
- an analyzed module-system file (`isModule: true`): its row has status `unsupported` (`lake shake` covers module
  files), and the report is `invalid`.

On any refusal but the last, `modules` is empty.

### The rule

For each module `N` whose reads decide anything, `Need(N)` is the set of modules that must stay in its reach:

- every module it read by name (`reads`), or every module of its reach if `readAll`;
- for each keyed read (`states`, `scopes`, `classes`), every module of its reach that provides entries for that key;
- every toolchain module of its reach: a toolchain `.olean` carries no digests, so the records cannot show what a
  compile read of it (`State.hasEntries`), and every one counts as read. Such a read is satisfied by any remaining
  import whose reach includes the module.

Removals are decided jointly over the whole graph, downstream before upstream, in one pass:

1. Modules are visited in reverse topological order of the header graph (every importer before its imports).
2. At an analyzed module `M`, `Req(M)` is `Need(M)` plus what its consumers, all already decided, rely on reaching
   through `M` (`Prop(M)`, step 4). `Init` entries are kept as given and never proposed for removal or addition, and so
   are the imports the manifest's `keep` pins. The proposed import set is those fixed imports and the unique
   smallest-reach set covering the rest of `Req(M)`: the members of `Req(M)` that neither another member nor a fixed
   import reaches. An import outside it is a removal; a member that is not an import is an addition, which replaces
   the removed imports through which `M` reached it.
3. A module that is not analyzed keeps its imports.
4. Each member of `Req(M)` that is not itself one of `M`'s final imports is reached through one of them, `a`. When
   `a`'s reach can change (`a` is analyzed, or an analyzed module is in its closure), the member is added to `Prop(a)`,
   so that `a`, decided later, keeps it in reach (a legacy re-export). Among several such `a`, one whose reach cannot
   change is preferred (a toolchain module, or one with no analyzed module in its closure), then header order.

This terminates after one visit per module: `Prop` flows only from importers to their imports, so a module's `Req` is
complete when it is visited, and no decision is revisited. Every module's `Need` holds in the final graph: by induction
from consumers to imports, each member of `Req` is an import or is in the `Req` of the import that carries it. A
removal is therefore never judged on its own: two imports that each carry a needed module are not both dropped
without the module staying in reach. Before it reports, `analyze` checks every `Need` again in the final graph.

### Output: the report

```json
{"version": 1, "status": "findings", "analyzed": 2,
 "modules": [
  {"name": ["MachCSL", "Foo"], "status": "findings",
   "remove": [["MachCSL", "Umbrella"]],
   "add": [{"import": ["MachCSL", "Bar"], "replaces": [["MachCSL", "Umbrella"]]}],
   "keep": [{"import": ["Std", "Data", "HashMap"], "carries": ["Std", "Data", "HashMap"],
             "why": "unrecorded", "consumer": null}],
   "pinned": [{"import": ["MachCSL", "Draft"], "reason": "an umbrella that gathers proofs"}]},
  {"name": ["MachCSL", "Baz"], "status": "clean", "remove": [], "add": [], "keep": [
    {"import": ["MachCSL", "Foo"], "carries": ["MachCSL", "Foo"], "why": "read", "consumer": null}],
   "pinned": []}],
 "errors": []}
```

- `status`: `clean` (no removal or addition anywhere), `findings`, or `invalid` (any `errors` row).
- `analyzed`: the number of analyzed modules; `modules` has one row each, in manifest order, with its own `status`
  (`clean`, `findings` or `unsupported`).
- `remove`, `add`, `keep`, `pinned`: legacy `import` lines, by module name; `Init` is never listed.
- `pinned[]`: each import the manifest's `keep` pins, with its reason, apart from the imports kept for what is read
  through them (`keep`).
- `keep[].carries`: one module of `Req` that the kept import carries, with `why`: `read` (the module read it),
  `consumer` (the downstream module `consumer` reads it through this import), or `unrecorded` (a toolchain module).
- `errors[]`: `{"module": name or null, "reason": text}`.
