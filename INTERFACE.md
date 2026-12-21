# `lake usage-imports`: an import minimizer from usage-cutoff records

`lake usage-imports` proposes, for each module of a given population, the imports it can drop and the imports that
replace them, from the `.usage` and `.resolved` records that Lean writes when the usage cutoff is on. It reads no
`.olean` of the analyzed tree and runs no build. It has two steps:

- `lake usage-imports project --manifest <chunk.json> [--out <readsets.json>]` turns the records of one chunk of modules
  into a compact read set per module. Its output depends only on that chunk's records and manifest, so a build caches it
  per chunk.
- `lake usage-imports analyze --manifest <manifest.json> --readsets <readsets.json> [--readsets <file> ...]
  [--out <report.json>]` runs one analysis over all read sets and the header graph, and writes the report.

Without `--out`, the output goes to standard output.

Every name in every file is a JSON array of its components, root first, each a string or a number
(`Lean.ModuleUsage.nameToJson`, `Lake.SidecarName`): `["MachCSL", "Foo", "Bar"]`. Never a dotted or `«»`-escaped
string. Every digest is 32 lowercase hex digits (`Lean.ModuleUsage.Digest`). Every path is used as given (relative
paths resolve against the working directory).

## Exit codes

| Command | 0 | 1 | 2 |
|---|---|---|---|
| `project` | every module of the chunk projected | (never) | missing, invalid or stale evidence, or a bad manifest or argument |
| `analyze` | every analyzed module is clean | findings: some module has a removal or an addition | missing, invalid or stale evidence, or a bad manifest or argument |

Any error of the command itself (an unreadable file, a malformed manifest, an unknown option) also exits 2, never 1.

## `project`

### Input: the chunk manifest

```json
{"version": 1,
 "modules": [
  {"name": ["MachCSL", "Foo"],
   "usage": "buck-out/.../MachCSL/Foo.usage",
   "resolved": "buck-out/.../MachCSL/Foo.resolved",
   "usageDigest": "<64 hex digits of SHA-256>:<size>",
   "resolvedDigest": "<64 hex digits of SHA-256>:<size>",
   "moduleDigest": "0123456789abcdef0123456789abcdef"}]}
```

- `usage`, `resolved`: the module's records, as Lean wrote them beside its `.olean` (`--usage`). Where a Lake pack
  (`.usepack`) is beside them, it is read as Lake reads it (`Lake.UsagePack.readSidecar`).
- `usageDigest`, `resolvedDigest`: the digests of the two records that the compile's `DIGESTS` publishes under `usage`
  and `resolved` (machcsl-riscv `rules/lean/tools/lean_usage_messages.py`, `file_digest`): the SHA-256 of the file's
  bytes in 64 lowercase hex digits, a colon, and its size in bytes in decimal. `project` hashes the bytes it reads the
  same way and refuses a mismatch, so the records it projects are the ones that compile wrote.
- `moduleDigest` (optional): the `.usage` field `moduleDigest`, `Lean.ModuleUsage.moduleDigestOf own`
  (src/Lean/Util/ModuleUsage.lean:263, written at :1650), the digest of the payload that `setLocalDigests` (:849)
  stores in the `.olean` and an importer reads back as `State.importedModuleDigest?` (:268). Given, it must match.

### What `project` refuses (exit 2, with an `errors` row per module)

- no `.usage` (the module was compiled with the cutoff off), or no `.resolved`;
- a record whose bytes do not have the digest the manifest gives, or a `.usage` whose `moduleDigest` is not the given
  one (a stale record);
- a `.usage` that does not parse, or whose `version` is not this toolchain's `Lean.ModuleUsage.usageVersion` (21);
- a `.resolved` whose bytes do not have the digest the `.usage` records (`resolvedDigest`), or that does not decode;
- an incomplete record: `noskip` set, `sealedReadsComplete` false, or any `sealedReads` (reads past the seal that no
  record covers).

### Output: read sets

```json
{"version": 1,
 "modules": [
  {"name": ["MachCSL", "Foo"],
   "usageDigest": "…", "resolvedDigest": "…", "moduleDigest": "…",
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

- `usageDigest`, `resolvedDigest`, `moduleDigest`: the binding the records were checked against, as the manifest gives
  it (`moduleDigest` as the `.usage` records it).
- `imports`: the direct imports whose `.olean` carried digests and that are not `module` files, as the compile saw
  them (`importedClosures`).
- `closure`: the number of imported modules whose `.olean` carried digests when the module compiled (`digested`), and
  the digest of their names in `Name.quickLt` order (`Enc.array`, `Enc.name`).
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
  {"name": ["MachCSL", "Foo"], "kind": "module", "analyze": true,
   "imports": [["MachCSL", "Bar"], ["Std", "Data", "HashMap"]],
   "usageDigest": "<sha256>:<size>", "resolvedDigest": "<sha256>:<size>", "prelude": false},
  {"name": ["Std", "Data", "HashMap"], "kind": "toolchain"}]}
```

- One `module` entry per non-toolchain module of the import closure of the analyzed population, analyzed or not, each
  with its header's direct imports and the record digests of its compile (`usageDigest`, `resolvedDigest`, as for
  `project`; `moduleDigest` optional). `analyze: true` selects the repo-owned population; the other entries only give
  the graph and the reads of downstream consumers.
- Every module that imports an analyzed module must be in the manifest: its reads constrain the analyzed module.
- `prelude: true` for a `prelude` file; any other module imports `Init` implicitly, which `analyze` never reports.
- `toolchain` entries are optional and hold a name only. A toolchain module has no `.usage` and no read set; `analyze`
  reads its header imports from the `.olean` in the sysroot of the Lake it runs under (`<sysroot>/lib/lean`). An import
  that is neither in the manifest nor in that sysroot is bad evidence (exit 2).
- Every `module` entry needs exactly one read set, from any of the `--readsets` files.

### What `analyze` refuses (exit 2; `modules` is then empty)

- a `module` entry with no read set, or two; a read-sets file with any `errors` row;
- a read set whose `usageDigest`, `resolvedDigest` or (where both give one) `moduleDigest` is not the manifest's (a
  stale read set);
- a read set whose `imports` are not all in the manifest's `imports`, or whose `closure` count or digest is not that of
  the manifest's closure's `module` entries (the record was made against another header graph);
- a read of a module outside the module's closure; an import that resolves nowhere; an import cycle.

### The rule

For each module `N` with a read set, `Need(N)` is the set of modules that must stay in its import closure:

- every module it read by name (`reads`), or every module of its closure if `readAll`;
- for each keyed read (`states`, `scopes`, `classes`), every module of its closure that provides entries for that key;
- every toolchain module of its closure: a toolchain `.olean` carries no digests, so the records cannot show what a
  compile read of it (`State.hasEntries`), and every one counts as read. Such a read is satisfied by any remaining
  import whose closure reaches the module.

Removals are decided jointly over the whole graph, downstream before upstream, in one pass:

1. Modules are visited in reverse topological order of the header graph (every importer before its imports).
2. At an analyzed module `M`, `Req(M)` is `Need(M)` plus what its consumers, all already decided, rely on reaching
   through `M` (`Prop(M)`, step 4). The proposed import set is the unique smallest-closure set covering `Req(M)`: the
   members of `Req(M)` that no other member reaches. An import outside it is a removal; a member that is not an import
   is an addition, which replaces the removed imports through which `M` reached it.
3. A module that is not analyzed keeps its imports.
4. Each member of `Req(M)` that is not itself one of `M`'s final imports is reached through one of them, `a`; it is
   added to `Prop(a)`, so that `a`, decided later, keeps it reachable (a legacy re-export). Among several such `a`, a
   toolchain module is preferred (its closure is fixed), then header order.

This terminates after one visit per module: `Prop` flows only from importers to their imports, so a module's `Req` is
complete when it is visited, and no decision is revisited. Every module's `Need` holds in the final graph: by induction
from consumers to imports, each member of `Req` is an import or is in the `Req` of the import that carries it. A
removal is therefore never judged on its own: two imports that each carry a needed module are not both dropped
without the module staying reachable.

### Output: the report

```json
{"version": 1, "status": "findings", "analyzed": 2,
 "modules": [
  {"name": ["MachCSL", "Foo"],
   "remove": [["MachCSL", "Umbrella"]],
   "add": [{"import": ["MachCSL", "Bar"], "replaces": [["MachCSL", "Umbrella"]]}],
   "keep": [{"import": ["Std", "Data", "HashMap"], "carries": ["Std", "Data", "HashMap"],
             "why": "unrecorded", "consumer": null}]},
  {"name": ["MachCSL", "Baz"], "remove": [], "add": [], "keep": [
    {"import": ["MachCSL", "Foo"], "carries": ["MachCSL", "Foo"], "why": "read", "consumer": null}]}],
 "errors": []}
```

- `status`: `clean` (no removal or addition anywhere), `findings`, or `invalid` (any `errors` row; no `modules` rows).
- `analyzed`: the number of analyzed modules, one `modules` row each, in manifest order.
- `keep[].carries`: one module of `Req` that the kept import carries, with `why`: `read` (the module read it),
  `consumer` (the downstream module `consumer` reads it through this import), or `unrecorded` (a toolchain module).
- `errors[]`: `{"module": name or null, "reason": text}`.
