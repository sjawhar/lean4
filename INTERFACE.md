# `lake usage-imports`: an import minimizer from usage-cutoff records

Revision 17, 2026-12-22.

Changes:

- Revision 17: one rule for every keyed read (section The rule, step 5): a read is exempt from the order check only
  where the order of its providers cannot change its value at this closure, that is when one module of the closure
  provides its key, or when its extension is listed by name with a merge that is commutative for the key read
  (`namespacesExt`'s scoped reads); otherwise its providers keep their order. A name read by name has providers
  besides its declaring module when other modules give it a non-local attribute (`.usage` version 41,
  `namedProviders`; the read sets' `named`), as `T.PA` and `T.PB` give `reclassified` two instance priorities, the last
  provider's winning (review-usage-imports-r4.md R4-1); those providers also stay in reach. A read set without `named`
  is refused. The instance-order marks keep Lean's public structures as they were (`SynthInstance.Context` and
  `Instance`, review-usage-imports-r4.md R4-2: Revision 16's fields are gone): `main`'s search is recognized by its
  context in a thread-local registry, `generate` marks the instance it tries by constant, and the writer maps each to
  its class; every mark is a name hash in static storage, so that marking allocates nothing on Lean's heap and moves no
  heartbeat (the toolchain of Revision 16 compiled 21 of F0's 29,900 outputs differently from Revision 10's,
  ARTIFACT.md).
- Revision 16: the order check of an instance read covers only the classes whose global instances reached the
  compile's code in their order: `.usage` version 40 lists them (`instanceOrderReads`), read sets carry them
  (`orderedClasses`), and a read set without the field keeps every class read checked. A class whose every search the
  compile's local instances answered, without trying a global candidate, cannot see a reorder of its providers
  (section The rule, step 5, which lists every code path that reaches the order). Format numbers are allocated by line
  (section `project`). The heartbeat budget is a stated boundary (section Limits). A whole-state read of
  `namespacesExt` keeps the order check, which Revision 13 had waived: `getNamespaces` enumerates the namespaces in an
  order that the order of their providers decides (review-usage-imports-r3.md R3-1); only its scoped reads, one
  namespace looked up, stay exempt. On F0, no compile of 9313 reads that whole state (Job
  `usage-imports-f0imports-pw2mq`'s read sets), so the change freezes no module there. Revision 17 replaces its marks,
  which added a field to `SynthInstance.Context` and to `Instance`.
- Revision 15: no file or rule changes; section Limits names what a module can do with the import-bookkeeping token.
- Revision 14: no file or rule changes. The readers that record a read as import bookkeeping moved out of Lean's core
  modules into `Lean.Compiler.ImportBookkeeping` and `Lean.Elab.ImportBookkeeping`, gated by a private token, so that
  the core modules keep their imports and their compiled code; on F0, the toolchain of Revision 13 compiled 7 of 29,900
  outputs differently from Revision 10's, whose Lean core is the base's (Job `usage-imports-f0outputs-xg6r6`).
- Revision 13: a reorder the order check refuses freezes only the analyzed modules whose edit moves the providers that
  changed places, not every edited module of the reader's closure; the scoped and whole-state reads of
  `namespacesExt` are exempt, as its imported state does not depend on the order of its providers. On F0, Revision 12's
  rule left 3 findings in 8702 analyzed modules, 5590 of them frozen by the order check (Job
  `usage-imports-f0imports-9xkkk`).
- Revision 12 (the review's round 2, review-usage-imports-r2.md): a module whose record is incomplete may have
  observed any header and any order in its closure, so it and every analyzed module of its closure are `unchanged`
  (R2-1; it replaces Revision 10's reading of the whole closure, and `why` `incomplete` is gone). A header
  observation of a module outside the reader's closure is refused (R2-3). The recorder's import-only readers are
  private, so only the import's own bookkeeping can list a read in `importBookkeeping` (R2-2). Lean core keeps
  `importModulesCore` as it was; the order check runs `Lean.importModulesDescribed`, beside it.
- Revision 11 (the cross-family review, review-usage-imports.md): `.usage` version 22 lists the reads only an import
  itself made (`importBookkeeping`), and only those leave `reads`, so a body read of an import's deprecation entry or
  package keeps the import (P1-1). Read sets carry the `headers` a compile read; an analyzed module whose header a
  module of the manifest read keeps every import (P1-2). The order of the providers of every instance, scoped-entry
  and whole-state read must be the same before and after the edit, by Lean's own import discovery; an edit that
  changes one is refused (P1-3). Rows carry `unchanged`, and `why` can be `unchanged`. Every field present must have
  its type, a read-sets row of a module outside the manifest is refused, and every error names its module (P2, P3).
- Revision 10: an incomplete record (`complete: false`: `noskip`, unsealed or unrecorded reads) no longer makes
  `analyze` invalid: its module counts as reading its whole closure, and its row says why (`incomplete`, and `why`
  `incomplete` on each kept import). F0 has 7 such compiles in 9313, which made the whole run invalid.
- Revision 9: every name of a read-sets file is an index into its `names` table. The table may hold `[]`, the root
  namespace, which a read set may name only in the namespace position of a scope pair: a compile at the root namespace
  reads `namespacesExt` there (ImportCone's replay of Revision 8, Job lc-import-r8-inputs-rvznw: the scope read of
  `UsageImportsFixture.«Notation.only»`; F0's records too), and Revision 8 refused it. In any other position, module
  names included, `[]` is bad evidence (exit 2). F0's read sets were 1.4 GB with the names spelled out.
- Revision 8: a manifest entry's `exports` names imports that must stay in the module's reach (an umbrella's
  re-exports) without pinning their direct edges; a kept row's `why` can be `exported`.
- Revision 7: strict `analyze` (exit 1) also prints each finding on standard error, one per line.
- Revision 6: `reads` leaves out two reads of each direct import that go with the import itself (its deprecation
  entry, its package); with them, every direct import counted as read and nothing was removable.
- Revision 5: a chunk row's optional `verdict` (the gate's usage verdict and its spec) lets a module whose earlier
  records the gate kept after an upstream import cut be analyzed: its read set says `verdict: "keep"`, and `analyze`
  then accepts a current closure that is a subset, by name, of the recorded one. Read sets carry the recorded closure
  by name (`names`, `closure`), no longer by count and digest. Section Limits.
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

Every error row is also printed on standard error. When strict `analyze` exits 1, it then prints each finding on
standard error, one per line, after the errors, so that a build that discards the report still shows them:

```
usage-imports analyze: MachCSL.Foo: remove import MachCSL.Umbrella
usage-imports analyze: MachCSL.Foo: add import MachCSL.Bar (in place of [MachCSL.Umbrella])
```

These lines name modules in Lean's string form, for a reader; the report is the machine-readable record. With
`--report-only` they are not printed.

## `project`

### Input: the chunk manifest

```json
{"version": 1,
 "modules": [
  {"name": ["MachCSL", "Foo"],
   "usage": "buck-out/.../MachCSL/Foo.usage",
   "resolved": "buck-out/.../MachCSL/Foo.resolved",
   "digests": "buck-out/.../MachCSL/Foo.digests.json",
   "verdict": {"result": "buck-out/.../MachCSL/Foo.verdict", "spec": "buck-out/.../MachCSL/Foo.spec.json"}}]}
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
- `verdict` (optional): the usage verdict that machcsl-riscv's gate wrote for this module in this build (#5063,
  tools/usage_cutoff/UsageVerdict.lean `usage_verdict verdict SPEC OUT`, declared by rules/lean/usage_cutoff.bzl
  `declare_usage_decision`): `result` is its OUT, one line, `keep` or `compile: <reason>`, and `spec` its SPEC, the JSON
  object the rule wrote for it. The line carries no digest: the gate's own inputs bind it to this build (the verdict
  checks the records' identity against the module's identity file of this build, its header, and the current
  projection and digests of each module of its closure, before it writes `keep`). So `project` reads the spec too, and
  takes a `keep` only for this module and these records: the spec's `module` (Lean's string form, `«»` escapes
  read as the gate reads them) must be the row's `name`, and its `entry` must give the `usage` and `resolved` digests
  that bind the row's records, and, when the row names a `DIGESTS` file, that file's own digest under `digests`.
  A `compile` line certifies nothing, as no `verdict` does.

### What `project` refuses (exit 2, with an `errors` row per module)

- no `.usage` (the module was compiled with the cutoff off), no `.resolved`, or no `DIGESTS` with both entries;
- a `verdict` whose line is neither `keep` nor `compile: <reason>`, or a `keep` whose spec names another module or
  other records (another `usage`, `resolved` or `digests` digest in its `entry`): a verdict for other inputs;
- a record whose bytes do not have the digest that `DIGESTS` (or the row) gives, or a `.usage` whose `moduleDigest` is
  not the given one: a stale record;
- a `.usage` that does not parse as Lake parses it (`Lake.UsageSidecar.parse?`), or whose `version` is not this
  toolchain's `Lean.ModuleUsage.usageVersion` (21 on round 2's base; a toolchain that moves the format moves it).
  Record format numbers are allocated by line, so that two members of the release never give one number two formats:
  the honest-route line takes the 20s (23 now), LINUX-4034's line the 30s (31, 32), and this member the 40s (40, its
  `instanceOrderReads`; 41, its `namedProviders`); where the release joins members, the joined format takes a number of
  its own;
- a `.resolved` whose bytes do not have the digest the `.usage` records (`resolvedDigest`), or that does not decode.

An incomplete record is projected, marked (`complete`). `analyze` keeps its module, and every analyzed module of its
closure, `unchanged` (the rule, step 3): the record may miss any read, a header or an order among them.

### Output: the read-sets file

The read-sets file is the compact bindings file of its chunk: for each module, the digests that bind its read set to
the records of its compile, and the read set itself. `analyze` takes the bindings from it and needs no `DIGESTS`.

```json
{"version": 1,
 "names": [[], ["Batteries", "Data", "List"], ["Inhabited"], ["Lean", "Meta", "simpExtension"],
           ["Lean", "Parser", "parserExtension"], ["MachCSL"], ["MachCSL", "Bar"], ["MachCSL", "Baz"]],
 "modules": [
  {"name": ["MachCSL", "Foo"],
   "usageDigest": "<sha256>:<size>", "resolvedDigest": "<sha256>:<size>",
   "moduleDigest": "0123456789abcdef0123456789abcdef",
   "complete": true, "incomplete": null, "verdict": null, "readAll": false,
   "imports": [6],
   "closure": [1, 6, 7],
   "reads": [1, 6],
   "headers": [],
   "states": [4],
   "scopes": [[3, 5]],
   "classes": [2],
   "orderedClasses": [2],
   "named": [],
   "provides": {"states": [], "scopes": [[3, 0]], "classes": []}}],
 "errors": []}
```

- `usageDigest`, `resolvedDigest`: the digests of the records projected; `moduleDigest`: the `.usage`'s.
- `complete`: false, with the reason in `incomplete`, when the record may miss a read: `noskip` set,
  `sealedReadsComplete` false, or a `sealedReads` entry (reads past the seal, which no record covers).
- `imports`: the direct imports whose `.olean` carried digests and that are not `module` files, as the compile saw
  them (the `.usage`'s `importedClosures`).
- `names`: every name that the file's read sets hold, once each, sorted; each component array of a module, an
  extension, a namespace or a class. Every name-valued field below holds indices into `names`, ascending, and
  `scopes` pairs of them. `[]` is the root namespace (`Name.anonymous`): the only position that takes it is the
  namespace of a `scopes` pair, read or provided (src/Lean/Namespace.lean:61-62 records a read of the namespace a
  compile looks up or registers, the root one included; src/Lean/Util/ModuleUsage.lean:796-797 keys a provided
  `namespacesExt` entry by its namespace). `analyze` refuses `[]` in every other position: a module, an extension or a
  class.
- `closure`: the recorded closure: the imported modules whose `.olean` carried digests when the module compiled (the
  `.usage`'s `digested`).
- `verdict`: `"keep"` when the row's `verdict` certified a keep of these records in this build (above), else `null`.
- `reads`: the modules the compile read by name: `used`, `found`, `readDecls`, `readModules`, `readHeaders`, `extra`,
  and every module of the `.resolved` groups (names whose defining module the compile looked up). A `readModules` row
  whose pair the `.usage` lists in `importBookkeeping` is left out: only the import itself read it (the header's
  deprecation check, `checkDeprecatedImports`, src/Lean/Elab/Import.lean:94; the C and LLVM emitters' per-import
  initializer calls, src/Lean/Compiler/LCNF/EmitC.lean:1016, :1061, src/Lean/Compiler/IR/EmitLLVM.lean:1377). The
  recorder lists a pair there only when nothing else read it (src/Lean/Util/ModuleUsage.lean, `writeUsage`), so a read
  by the compile's own code of the same entry stays a read. Only those callers can record a read there: the native hook
  is private to `Lean.Compiler.ImportBookkeeping`, and its readers take a token whose constructor and one value are
  private to `Lean.ImportBookkeepingToken`, which only those callers `import all` (the Lake test
  `importBookkeepingCensus` lists them).
- `headers`: the imported modules whose header (their imports, `EnvironmentHeader.moduleData`) the compile read
  (`readHeaders`).
- `readAll`: the compile read every module (`foundAll`, or `resolvedAll`).
- `states`, `scopes`, `classes`: keyed reads of the whole state of an extension (`readStates`), of one namespace's
  scoped entries (`readScopes`), and of one class's instances (`readInstances`). `analyze` resolves each to the modules
  of the closure that provide entries for that key.
- `provides`: the keys this module provides entries for (its own `extMods`, `extScopes`, `extInsts`).
- `orderedClasses`: the classes of `classes` whose global instances reached the compile's code in their order (the
  `.usage`'s `instanceOrderReads`): instance synthesis tried a global candidate of the class, or code received the
  candidates (step 5 of the rule lists the paths). Absent in a read set of an older projection: `analyze` then takes
  every class of `classes`.
- `named`: each name the compile read by name that more than one module of its closure provides, as `[name,
  [provider, ...]]`: a name the `.usage` lists under several declaring modules (`found`, `used`), or one that modules
  of the closure give a non-local attribute (the `.usage`'s `namedProviders`), with the modules that declare it.
  Required: without it the tool cannot tell how many modules provide a name read by name, and `analyze` refuses the
  read set.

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
   "keep": [{"module": ["MachCSL", "Draft"], "reason": "an umbrella that gathers proofs"}],
   "exports": [["MachCSL", "Bar"]]},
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
- `exports` (optional): imports whose modules the module re-exports, as an umbrella does: each must stay in the
  module's reach, but not as a direct import. `analyze` puts them in the module's `Need` (section The rule), so a
  direct edge to an exported module is proposed for removal when another kept import reaches it, and kept otherwise.
  `keep` stays for edges that must stay as they are. A name of `exports` that is not among the module's effective
  imports is bad evidence (exit 2). `exports` is in the analysis manifest, not the chunk manifest, since only the
  analysis manifest holds the effective imports it is checked against.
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

- a field present with the wrong type, in the manifest (`kind`, `isModule`, `analyze`, `imports` and each import's
  `module`, `all`, `public`, `meta`, `keep` and each pin's `module` and `reason`, `exports`) or in a read-sets file
  (`names`, `errors`, each row's bindings, `complete`, `incomplete`, `verdict`, `readAll`, `named` and each index
  list); an index that is not a natural number below the size of `names`, a scope that is not a pair of indices: an
  error row of the module whose entry or row it is, or of no module where the file itself is malformed;
- a read set without `named` (a projection older than Revision 17): the tool cannot tell how many modules provide a
  name it read by name;
- a `module` entry with no read set, or two; a read set of a module the manifest does not list, or of a toolchain
  module; a read-sets file with any `errors` row;
- a read set whose `imports` are not all among the manifest's imports of that module;
- for a legacy module, a recorded closure (`closure`, by name) that is not the set of the `module` entries the
  manifest's graph puts in its closure: the record was made against another header graph. With `verdict: "keep"`, the
  current closure may be smaller than the recorded one, never larger: every module of the current closure must be in
  the recorded closure, by name. That is the case of a module the gate kept after an upstream import cut shrank its
  closure. The subset is checked here, by names, from the read set; the verdict is what makes a smaller closure
  admissible at all (it certified the keep for this build's inputs), so a smaller closure without it is refused. A
  count is never taken as evidence of a subset;
- a read, a header observation (`headers`) or a provider of a name read by name (`named`) outside the module's
  closure; an import that resolves
  nowhere; an import cycle; a `keep` or an `exports` name that is not an import of its module;
- an analyzed module-system file (`isModule: true`): its row has status `unsupported` (`lake shake` covers module
  files), and the report is `invalid`.

On any refusal but the last, `modules` is empty.

### The rule

For each module `N` whose reads decide anything, `Need(N)` is the set of modules that must stay in its reach:

- every module it read by name (`reads`), or every module of its reach if `readAll` or if its record is incomplete
  (`complete: false`);
- every module its manifest entry exports (`exports`);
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
3. A module that is not analyzed keeps its imports, and so does an analyzed module that is `unchanged`: one whose
   header a module of the manifest read (its `headers`: changing its imports would change what that module read);
   one whose record is incomplete, and every analyzed module in the closure of a module whose record is incomplete
   (such a record may miss any read, so the module's closure, its headers and its discovery order stay as they are);
   and one whose edit the order check below refused.
4. Each member of `Req(M)` that is not itself one of `M`'s final imports is reached through one of them, `a`. When
   `a`'s reach can change (`a` is analyzed, or an analyzed module is in its closure), the member is added to `Prop(a)`,
   so that `a`, decided later, keeps it in reach (a legacy re-export). Among several such `a`, one whose reach cannot
   change is preferred (a toolchain module, or one with no analyzed module in its closure), then header order.
5. The order check. A read is exempt from it only where the order of the providers of its key cannot change the value
   it read at this closure: when at most one module of the closure provides the key, or when the key belongs to an
   extension listed by name whose merge is commutative for the key read. Every other read keeps its providers in their
   order. The keys, with their providers, are: each ordered class (`orderedClasses`, below) with the modules that
   provide instances of it; each namespace scope (`scopes`) with the modules that provide entries scoped to it; each
   whole state (`states`) with the modules that provide entries of the extension; and each name read by name that more
   than one module provides (`named`): the modules that declare it and those that give it a non-local attribute. The one
   listed extension is `namespacesExt`, for its scoped reads alone: each looks one namespace up (`isNamespace`,
   `registerNamespace`, src/Lean/Namespace.lean:64-75), and the entry it finds joins its providers' commutatively, a
   namespace being public when any provider makes it public (:41-46). A whole-state read of it is checked:
   `Environment.getNamespaces` (:77-79) iterates the imported hash map, whose order within a bucket is the order of the
   providers (review-usage-imports-r3.md R3-1; the Lake test `usageImports`, `T.NsEnumUse`).

   For every module `N` of the manifest whose closure the plan changes, and every checked key of `N` with two
   providers or more in `N`'s closure, the order in which Lean discovers its providers is computed before and after
   the plan with Lean's import discovery over the described headers (`Lean.importModulesDescribed`:
   `importModulesCore`'s discovery, beside it, with a header reader in place of the files, and
   `ImportState.discoveryOrder`): an added import goes after the module's remaining imports, in name order. Where an
   order differs, take the first two providers whose places differ; every analyzed module of `N`'s closure, and `N`,
   whose plan adds or removes an import that reaches one of them becomes `unchanged` (every one whose imports the plan
   changes, if none does), and the plan is made again from step 1.

   A name read by name is a lookup of one declaration's entries, such as `Meta.getInstancePriority?`,
   `Meta.isInstanceCore` and `Meta.getInstanceAttrKind?` (src/Lean/Meta/Instances.lean:369-386): its value is the last
   provider's entry, and a module that gives an imported declaration a non-local attribute (the `attribute` command,
   src/Lean/Elab/Declaration.lean:336-340) is one more provider (review-usage-imports-r4.md R4-1, the Lake test
   `usageImports`, `T.PriorityUse` and `T.PriorityOne`). Each provider of a name read by name also stays in reach.

   A class read that is not ordered is one whose every search the compile's local instances answered: synthesis tries
   the candidates from the last, and the locals come after the globals (src/Lean/Meta/SynthInstance.lean:242-251), so a
   search that ends before reaching a global candidate takes nothing from the globals' order but their number, which a
   kept reach keeps. Every path by which the order of a class's global instances reaches code records the class as
   ordered, or records a whole-state read that the check covers:
   - `Lean.Meta.SynthInstance.getInstances` (SynthInstance.lean:262), the public reader of the candidates, used by
     `Lean.Elab.ConfigEval` (src/Lean/Elab/ConfigEval/Util.lean:68) and open to any metaprogram: records the class
     (SynthInstance.lean:221);
   - `SynthInstance.mkGeneratorNode?` (:283), which returns a generator node holding the candidates: records the class;
   - the search's own nodes, `newSubgoal` (:292): unrecorded only in `SynthInstance.main`'s search, whose state no
     caller receives; `main` registers its context for the search in a thread-local registry (:725,
     `Lean.noteSynthMainEnter`), and any other run of the search's steps records the class;
   - `generate` (:658) records each global candidate it tries, a constant, as opposed to a local one, a free variable;
     the usage writer maps it to its class, the head of its instance entry's first key, and counts every class read as
     ordered if a tried candidate has no exported entry (`ModuleUsage.instanceOrderReadsOf`);
   - the trace class `Meta.synthInstance.instances` prints the candidates in their order: with it on, the class is
     recorded (:252-255);
   - the whole discrimination tree and the erased set, `Meta.getGlobalInstancesIndex` and `Meta.getErasedInstances`
     (src/Lean/Meta/Instances.lean:362-366), and `instanceExtension.getState` (the `instance` attribute's erase,
     :353): a read of `instanceExtension`'s whole state (`states`);
   - default instances, `Meta.getDefaultInstances` and `Meta.getDefaultInstancesPriorities` (:442-447): a read of
     `defaultInstanceExtension`'s whole state (`states`).
   The marks are name hashes in static storage (src/library/usage_digest.cpp, `hash_mark_set`): marking allocates
   nothing on Lean's heap and keeps none of its objects, so that it moves no heartbeat of the compile. The Lake test
   `usageImports` checks that a direct reader of the candidates (`T.GhostReader`) and a search that tried a global
   (`T.PickConsumer`) are ordered, and a search answered by a local instance (`T.GhostUse`) is not.

One plan visits each module once: `Prop` flows only from importers to their imports, so a module's `Req` is complete
when it is visited, and no decision is revisited. The order check repeats the plan only after freezing at least one
more module (an order of `N` can change only if the plan changes a module of `N`'s closure, or `N`), so the rounds
end; every round checks every reader again, so a freeze too narrow for one round is widened by the next. Every
module's `Need` holds in the final graph: by induction from consumers to
imports, each member of `Req` is an import or is in the `Req` of the import that carries it. A removal is therefore
never judged on its own: two imports that each carry a needed module are not both dropped without the module staying
in reach. Before it reports, `analyze` checks every `Need` again in the final graph.

### Output: the report

```json
{"version": 1, "status": "findings", "analyzed": 2,
 "modules": [
  {"name": ["MachCSL", "Foo"], "status": "findings",
   "remove": [["MachCSL", "Umbrella"]],
   "add": [{"import": ["MachCSL", "Bar"], "replaces": [["MachCSL", "Umbrella"]]}],
   "keep": [{"import": ["Std", "Data", "HashMap"], "carries": ["Std", "Data", "HashMap"],
             "why": "unrecorded", "consumer": null}],
   "pinned": [{"import": ["MachCSL", "Draft"], "reason": "an umbrella that gathers proofs"}], "incomplete": null,
   "unchanged": null},
  {"name": ["MachCSL", "Baz"], "status": "clean", "remove": [], "add": [], "keep": [
    {"import": ["MachCSL", "Foo"], "carries": ["MachCSL", "Foo"], "why": "unchanged", "consumer": null}],
   "pinned": [], "incomplete": null, "unchanged": "its header is read by MachCSL.Qux"}],
 "errors": []}
```

- `status`: `clean` (no removal or addition anywhere), `findings`, or `invalid` (any `errors` row).
- `analyzed`: the number of analyzed modules; `modules` has one row each, in manifest order, with its own `status`
  (`clean`, `findings` or `unsupported`).
- `remove`, `add`, `keep`, `pinned`: legacy `import` lines, by module name; `Init` is never listed.
- `pinned[]`: each import the manifest's `keep` pins, with its reason, apart from the imports kept for what is read
  through them (`keep`).
- `incomplete`: why the module's record may miss a read (`noskip` set, `sealedReadsComplete` false, or reads past the
  seal), or `null`. The module is then `unchanged`.
- `unchanged`: why none of the module's imports may change (step 3), or `null`.
- `keep[].carries`: one module of `Req` that the kept import carries, with `why`: `read` (the module read it),
  `exported` (the manifest's `exports` names it), `consumer` (the downstream module `consumer` reads it through this
  import), `unrecorded` (a toolchain module), or `unchanged` (the module is `unchanged`).
- `errors[]`: `{"module": name or null, "reason": text}`.

## Limits

The proposals are candidates that the records support, not proofs. Each of these is a way a proposal can be wrong or
weaker than it could be; the first is why every accepted removal must be confirmed by a real build before it lands.

- Import order outside the recorded keys. The order check covers every instance, scoped-entry, whole-state and named
  read the records name; a read that depends on import order and that no recorder names is not covered. Confirm each
  accepted removal with a build.
- The providers of a name read by name are its declaring modules and the modules that give it a non-local attribute
  through the `attribute` command (`indirectModUseExt`, which the cutoff itself relies on to rebuild an importer when
  such a module changes). A metaprogram that adds entries for an imported declaration another way is not seen as a
  provider of that name, by this tool or by the cutoff.
- Heartbeats, a boundary of the whole tool that no check covers. The analysis assumes that an edited compile does no
  more heartbeat-counted work than its record shows. Heartbeat counts are not a function of what a compile reads:
  LINUX-4034 (HbShifts) found that they move with heap layout, so after an edit a search close to its budget inside
  `first` or `try` can run out and take another branch, though the record of the original compile is not `noskip` (a
  compile that ran out records `noskip`, src/Lean/Util/ModuleUsage.lean, `writeUsage`). Confirm each accepted removal
  with a build.
- The order check sees the providers that read sets name (`provides`). A toolchain module has no read set, so the
  order of toolchain providers among themselves and against the tree's is not checked; an edit can move a toolchain
  module only by removing or adding an import through which it is reached.
- Toolchain modules carry no usage digests (`State.hasEntries`), so no record shows what a compile read of them: every
  toolchain module of a closure counts as read. An import that is the only path to a toolchain module is kept, or is
  replaced by an import of that toolchain module.
- Whole-state reads. Every compile records a read of the whole state of some extensions (the parser, macros, the
  attribute table and others, read when imports load): every module that provides entries for one of them is needed
  by every module that reaches it. Such modules are kept wherever they are reached.
- Specialization-cache lookups (`specLookups`) are not needs: a removed provider makes the compiler specialize
  locally, which changes code, not what compiles.
- A module outside the manifest that imports an analyzed module cannot be protected: its reads are not in the
  analysis.
- Reach for analyzed modules is Lean's for a legacy importer (section Reach); a module-system file is not analyzed.
- A workspace module that does `import all Lean.ImportBookkeepingToken` can have its own reads listed as import
  bookkeeping, which this tool then does not count as needs (the cutoff still counts them as reads); the Lake test
  `importBookkeepingCensus` watches that the toolchain's own holders of the token stay its four callers, and a
  workspace's holder shows as that `import all` in its header.
