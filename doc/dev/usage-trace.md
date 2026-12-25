# Question traces: when Lake keeps a module's earlier outputs

This page is the reference for three parts that must agree: the recorder in Lean (`src/Lean/Util/ModuleUsage/`), the
decision in Lake (`src/lake/Lake/Build/Usage/`), and the gate that a Buck build runs before it compiles a module. The
sections C1 to C7 are the contracts between them.

## What a keep means

A keep is Lake's reuse of the outputs of an earlier compile of a module in place of compiling it again. A module keeps its
earlier outputs exactly when every question that compile recorded still gets the same answer. A question is one lookup
that the compile made of data it imported, for example "which module provides the name `Demo.helper`, and what kind of
constant is it?" (C1); its answer is a 16-byte digest of what the lookup found, and "absent" is an answer. The earlier
compile wrote its questions and answers in its trace (`.qtrace`, C2). Lake finds earlier compiles by the module's
compile identity, a digest of the module's own inputs that leaves out every import's contents (C3), and answers each
recorded question again from the contribution records (`.qcontrib`, C2) of the modules it imports in this build,
without loading any `.olean`. One function, `Lake.Usage.decide` (C5), makes this decision for `lake build`,
`lake explain` and `lake decide`. Lake's own build trace stays the fast path: a module whose inputs and imports did not
change is up to date, and Lake makes no decision for it.

## C1. The question vocabulary

A question is a kind, a key, a selector and, for the kinds `const` and `modulesUnder`, a field. Its answer is a
`Lean.ModuleUsage.Digest`: 16 bytes, the first 128 bits of a SHA-256 (`src/Lean/Util/ModuleUsage/Basic.lean`). The
kinds, fields, views and selectors are defined once, in `src/Lean/Util/ModuleUsage/Question.lean`, for the compile's
writer and for Lake's answerer. Terms used below:

- The closure of a module: every module it imports, directly or through other imports. The setup file that Lake or
  Buck gives `lean` (`--setup`, `Lean.ModuleSetup`) lists the closure in `importArts`: each closure module's files.
- The effective import of a closure module (`ClosureEntry`): `importAll`, `isExported`, `isMeta`, `irPhases`, `hasData`
  and `hasIR`, the fixed point of Lean's `importModulesCore` over every import path that reaches the module (plain,
  `public`, `import all`, `meta`). Lake's answerer computes it from the contribution records' direct imports.
- The import order: the order in which Lean's `importModulesCore` loads the closure, each module after its imports, at
  its first discovery.
- A view (`View`): one body of data a closure module contributes. A non-module file has one view, `plain`; a `module`
  file has its `exported` view and its `private` view (what `import all` loads); a module with an IR part also has the
  `ir` view, the extension arrays of its last IR part.
- The loaded view of a contributor: the module data Lean's import builds its extension arrays and kernel constants
  from (`ImportedModule.mainModule?`). With `hasData`, the `private` view when the module is a `module` file whose
  effective import has `importAll`, else the `exported` view (`plain` for a non-module file); without `hasData` (an
  import that loads only IR), the `ir` view.
- A contributor to a key: a closure module that has an item under that key in the view its selector chooses.

Rules for every kind:

- R1, absent: `Digest.absent` (16 zero bytes) means "there is no such thing". A lookup that found nothing records its
  question with this answer, so a module that later provides the thing changes the answer.
- R2, sparse: a module with no item under a key contributes nothing to that key's answer. A union answer folds, in the
  import order, only the contributors to the key, plus the toolchain modules' contributions. So a module that joins or
  leaves the closure with nothing under the key leaves the answer unchanged. A toolchain module's items are functions
  of its own written data only, with no Merkle edges: each constant's `localHash`, each entry array's object digest,
  computed by one shared function both by the toolchain build's readback (C3 step 4) and by an importer's writer. For
  `Init`, `Std`, `Lean` and their submodules every byte of that data is bound by `compilerDigest`, which is in the
  identity, and their contribution records by `coreContribDigest` (C3). For every other toolchain module (`Lake`,
  `LeanChecker`, `LeanExport`, `LeanIR`, `Leanc`) each answer also mixes the exact SHA-256 (the manifest's exact
  projection) of the `.olean` parts, `.ir`, `.ir.sig` and `.qcontrib` of every such module in the importer's closure
  (`Lean.ModuleUsage.outsideRow?`), so a change to one changes all their answers. The `.qcontrib` is in the mix because
  a decision answers from it: its output binding names the parts, but nothing derives its items from them again, so a
  record edited with its manifest line would otherwise give the answers of data that no part holds.
- R3, relative order: an ordered answer is the digest of the matching items in the import order of their providers,
  never an absolute position.
- R4, provenance: each answer has two parts. The imported part is the same for every command of a compile. The local
  part is computed over the earlier commands of the same module. The question table holds the imported part; each
  command's row holds the local parts that command saw (C2). So a key that a later command changes, such as a
  docstring replaced through `addDocStringCore`, has a different local answer per command. Lake's module decision
  compares imported parts only, because the module's own source is in its identity; the local parts and the
  `.qcontrib` section `byCommand` are recorded for reusing single commands, which needs both parts.
- R5, import time: an extension whose import callback is declared pure (`ImportReadPolicy.pureImport`) records nothing
  at import; any other records a `whole` question for that extension when the callback runs. A registration made
  outside the toolchain's own initialization has no `ToolchainMark`, gets `ImportReadPolicy.strict`, and so its
  callback is not pure.
- R6, views: each contributor's view is chosen first, for the whole answer, by the accessor the read went through (its
  selector), never by the question's kind or the exporting scope alone. Its rows under the key are then looked up in
  that view's complete row set only: a key the chosen view lacks contributes nothing (R2), or is absent (R1) for a
  single-provider kind, and no row of another view stands in for it. The writer tags every recorded read with its
  accessor's selector, at the read. A question read through two selectors is two questions; where a recorder cannot
  tell which selector served a read, the writer records the question under every selector that could have, so all must
  hold. `tests/elab/usageAccessorCensus.lean` lists every recorder call site in `src/Lean` with its selector and its
  precision class, and fails on a site with neither. The self-check (C5) compares every recorded answer with the
  answerer's, so a selector or view that differs from what Lean served shows as a self-check miss, never as a keep.
- Precision classes: each recorder call site declares how what it records stands to the finest model of its read.
  `exact`: the read has an exact model in this table, and the site records it at that kind (a lookup records `const`
  or `resolve`, a keyed read its key's row). `wholeRead`: the operation itself returns a whole set, as
  `SimpExtension.getTheorems` returns the simp extension's whole state, so its coarse kind is its model.
  `coarsePending(kind, slice)`: the read has a finer model, `kind` (a kind and a field), that `slice` of the plan
  delivers and that has not landed, so the site still records a coarser kind; that slice changes the site to `exact`.
  Every call site of one recorder kind has one class (`Lean.ModuleUsage.classOfRead`), so sites of different classes
  call different recorders, and the writer's own questions have the classes of `Lean.ModuleUsage.writerSites`. The
  trace stores with each question the classes of every site that asked it (C2). Classes change no answer: the answerer
  and the self-check never read them; the gate's precision check reads them. The census reads the slices this binary
  registers (C3's slice manifest) and fails on a `coarsePending` class whose slice is registered or whose kind the
  table below gives to another slice, and on an `exact` site that records a finer kind whose slice is not registered.

| Finer kind | Slice that delivers it |
| --- | --- |
| `index` | S5a |
| `private`, `privateIn` | S5f |
| `const` field `sig`, `const` field `value` | S5h |
| `extra` field `decl` | S5k |
| `code`, `inits` | S5i |
| `tables` | S5g |

The classes: by-name reads of one constant, reads of a constant's statement (`sig`: the term mentions, the own-table
readers of Class, Instances, MatcherInfo and Structure, the reducibility status, the kind-only lookups) or of its value
(`value`: the kernel's unfold, `getUnfoldableConst?`), a declaration's stored axioms (`entry Lean.exportedAxiomsExt`),
provider lookups, keyed entries, scopes and the closure's single facts are `exact`; an extension's whole state
(`getState`, `modifyState`, import callbacks, `ModuleData.entries`), every module's headers and kernel data, the
name-to-module map and the module lists are `wholeRead`; instance synthesis is `coarsePending(index, S5a)`; the extra
module uses are `coarsePending(extra decl, S5k)`; compiler code is `coarsePending(code, S5i)` and the initializers
`coarsePending(inits, S5i)`; the compiler tables and an imported unification hint are `coarsePending(tables, S5g)`.

| Selector | Accessors | Contributors and rows |
| --- | --- | --- |
| `publicConst` | `Environment.find?`, `contains` and `findAsync?` while the environment is exporting (the public base, `publicImported`) | closure modules whose effective import has `isExported`, each through its exported view; `isExported` is part of the answer |
| `privateConst` | the same accessors while not exporting (the private base, `privImported`) | every closure module through its loaded view |
| `provider` | `getModuleIdxFor?` and `const2ModIdx`, which module provides a name | every closure module through its loaded view, whatever the exporting scope |
| `loaded` | `getModuleEntriesRaw` at level `exported` and the extensions' imported states (map and tag declaration extensions, docstrings, declaration ranges, scoped entries, instances, tables, the specialization cache, whole states, headers) | each contributor through its loaded view: a docstring that only the private view has is present for an `import all` reader even while exporting; an IR-only import gives its IR part's entries |
| `ir` | `getModuleIREntriesRaw` and `runInitAttrForMod` | rows by IR selector (phase `runtime` or `comptime`), contributors by effective `irPhases`, `hasData` and `hasIR`, as the loader combines them |
| `closure` | the kinds answered from the closure itself (rows 18 to 24) | no contributor's rows; `closureLoads` reads each declarer through its loaded view |

A read of `getModuleEntriesRaw` at any other level (the server's arrays) is not answered: it sets the trace flag
`serverImports`, and the entry is uncacheable.

| Tag | Kind | Key | Answer | Answered from (`.qcontrib` section) |
| --- | --- | --- | --- | --- |
| 1 | `const` | name, field `semantic` | the constant's meaning digest, a Merkle digest (`State.digestOf`): a reference through its compiled code takes the referenced constant's `semantic`, any other reference its `sig` | `consts` |
| 1 | `const` | name, field `exact` | the constant's exact digest, which covers its compiled interface; entries that other modules add for the name are under `tables` | `consts` |
| 1 | `const` | name, field `value` | digest of what an unfolding reads: the constant's `sig`, its value, and the `sig` of each constant its kernel data names | `consts` |
| 1 | `const` | name, field `sig` | digest of the constant's statement: its type, universe names, kind, a definition's hints and safety (an axiom, inductive, constructor, recursor or quotient: all its kernel data), and its own module's entries for it in the own tables that hold no compiled code (its reducibility status, instance entries, class, structure and matcher info among them), closed over the `sig` of each constant its type names | `consts` |
| 2 | `resolve` | name | digest of (providing module, kinds byte) | names in `consts` |
| 3 | `ns` | name | the namespace's visibility: absent, private or public | `namespaces` |
| 4 | `entry` | extension, declaration name | ordered digest of the extension's entries for that name (docstrings, declaration ranges) | `entries` |
| 5 | `scope` | extension, namespace | ordered digest of the scoped entries for that namespace | `scopedEntries` |
| 6 | `modEntries` | extension, module | digest of that module's entries | `modEntries` |
| 7 | `header` | module | digest of the module's header | `header` |
| 8 | `index` | extension, trie, query words | ordered digest of the entries the retrieval returned | `index` |
| 9 | `inst` | class | ordered digest of the class's instances | `instances` |
| 10 | `code` | name | digest of the compiled code of the name and of what it calls | `code` |
| 11 | `spec` | specialization key digest | ordered providers | `spec` |
| 12 | `whole` | extension | ordered digest of the extension's entries | `whole` |
| 13 | `allConsts` | none | ordered digest of every closure module's `consts` digest | `consts` |
| 14 | `allResolved` | none | ordered digest of every closure module's provided names | names in `consts` |
| 15 | `tables` | none; every compile asks it | ordered list of (module, digest) over the closure modules whose cross-module compiler tables, less the derived constants of their own declarations, are not empty (R2) | `tables` |
| 16 | `inits` | none; every compile asks it | ordered list of (module, digest of the code of the `[init]` declarations that the module's effective `irPhases`, `hasData` and `hasIR` make available, read through `ir`) over the closure modules that have any | `inits` |
| 17 | `extra` | module, selector | the module's `moduleDigest` in the view its selector chooses | `moduleDigest` |
| 18 | `closureLoads` | none; every compile asks it | ordered digest, per kernel name that two or more closure modules declare, of every declarer's (module, exact digest: type, universe names, kind, value of a definition) | `consts` |
| 19 | `module` | module name | the module's whole effective import in the closure, or absent; its position and its order against other modules are rows 21 and 22 | closure membership, from `importArts` |
| 20 | `modules` | none | ordered digest of the closure's module names, each with its whole effective import | the closure |
| 21 | `moduleIdx` | module name | the module's position in the import order, as a number | the import order |
| 22 | `moduleOrder` | two module names | which of the two comes first in the import order | the import order |
| 23 | `toolchainInfo` | none | the build githash | COMPILE.json's `toolchain_githash` |
| 24 | `modulesUnder` | name prefix P | field `anyRuntimeIR`: whether some closure module under P (by `Name.isPrefixOf`, quoted components included) has `irPhases` other than `comptime`; field `list`: ordered digest (R3) of (module, whole effective import) over the closure modules under P, absent when none (R2) | closure membership and `irPhases`, from `importArts` |

The recorder asks every kind but `index` and `code`: an index retrieval records a `whole` question of its extension,
and a read of interpreted code records an `extra` question of each closure module.

Which field of `const` a read asks: a read that gets the statement alone asks `sig`. These are the terms that name the
constant, `Environment.findConstSig?` and `findConstVal?` (whose results hold no value), the kernel's lookups (the
kernel reads a value only where it unfolds it), the lookup of `getUnfoldableConst?`, and the readers of a
declaration's own entries in the own tables (its reducibility status, class out-params, instance entries, structure and
matcher info). A read of the value asks `value`: the kernel's unfold, and `getUnfoldableConst?` when it returns a
constant to unfold or shows one to a caller's `canUnfold` predicate. A read that gets the whole constant (`find?`,
`findAsync?`, `getConstInfo`, `contains`, the other attribute readers) asks `exact`, and code that runs the
constant's compiled code asks `semantic`. The digests a module writes into its own `.olean` take an imported
constant's `sig` where only a term references it, so an edited proof upstream reaches no output of a module that only
states with it. The axioms a module's declarations take from an imported one are their own question
(`entry Lean.exportedAxiomsExt`). The helpers that record `sig` while the constant they give still holds the value
(`ImportedConsts.findConstSig?`, `ConstMap.findSig?'`, `Environment.findAsyncSig?`, the kernel's export
`lean_environment_find_sig`) are private members of the sealed set (`Lean.sealedDataReaders`): a module that reaches
one is marked `sealed`.

Where the module-list kinds are recorded: `getModuleIdx?` records `module`. `ModuleIdx` is opaque: its `toNat`,
`Repr` and `ToString` record `moduleIdx` for the module at that index, and its `compare` and `<` record `moduleOrder`.
Comparing two `ModuleIdx` handles for equality, or using them as map keys, records nothing: `Hashable ModuleIdx`
hashes the module's name, so a map keyed by handles iterates in an order that does not depend on positions.
`allImportedModuleNames` and the accessors that replace the private `EnvironmentHeader` fields `modules`,
`moduleNames` and `importAllModules` record `modules`; `resolvePrivateName` reads that whole list, since a module of
any prefix can declare a private name in any namespace. `usesModuleFrom env P`, which every compile that emits C runs
for `Lean`, records `modulesUnder` with the field `anyRuntimeIR`. `Lean.githash` and `versionString` are uncached
functions (`(_ : Unit := ())`, `@[never_extract, noinline]`) whose extern records `toolchainInfo` on every read; every
other C++ use of `LEAN_GITHASH` goes through that extern, or is the `.olean` stamp or the `--githash` flag.
`Lean.toolchain` reads only bytes of `bin/lean` that `compilerDigest` binds, so it is neither recorded nor uncached.

Files and the process environment are not C1 questions. The read record (`lean --reads`, `src/Lean/Util/ReadRecord.lean`)
lists every observation that code in a compile makes of files, sockets, processes and the environment. Lake's classifier
(`Lake.ModuleReads.classify`, `src/lake/Lake/Build/ModuleReads.lean`) turns each observation it can key into an `io`
check, which the decision answers by observing the file again; an observation it cannot key makes the entry
uncacheable (`uncacheable:io`). TCP and UDP operations are such observations. Only the import loader's own
header-phase loads (phase `h`) of files listed in the compiler-digest manifest (C3) are keyed by `compilerDigest`.
Every other observation of a toolchain path (an open, read, digest, `mmap`, `exec`, `dlopen` or listing by
compile-time code, of `bin/lean`, `lib/lean/Lake/**` or anything else) is an exact-byte `io` check: normalization
serves only the compiler identity and never stands for byte equality.

Trace flags. Each flag makes the entry uncacheable, and the decision's reason names it:

- `heartbeats`: a heartbeat limit was exceeded during the compile, even where the exception was caught
  (`Core.heartbeatExhausted`). Heartbeats count allocations, so a compile of the same inputs need not reach the limit at
  the same point.
- `recorderHeap`: the recorder heap was not reserved, so the compile recorded no reads.
- `incrLoaded`: the compile loaded an `--incr-load` snapshot, whose reused commands' reads this process cannot
  reconstruct.
- `serverImports`: the header loaded the imports in the language server's mode, which loads the server level of
  `module` imports.
- `sealed`: a sealed read or a refused descriptor (`noteUsageRefused`). The sealed set (`Lean.sealedDataReaders`) holds
  the readers of imported data that record no question; a compile that names one, by `open private` for example, is
  never kept. `Lean.refuseDescriptor` refuses an extension descriptor that is not the one registered for its state
  index.
- `treeIncomplete`: the index recorder dropped a query.
- `io`: the compile's reads cannot be reconstructed (metadata unavailable), or it made sealed reads (`sealedReads`).
- `runtime`: a mapping of the compile's process could not be matched to its file, so the compile has no
  `runtimeDigest` (C3); the rule is `uncacheable:runtime`.

`attributionComplete` (false when a read happened outside every command) is no refusal for module reuse; only a reuse
of single commands needs it.

## C2. Records

`lean` writes three records, with the flags `--qtrace=FILE`, `--qcontrib=FILE`, `--qtimes=FILE` and
`--qtrace-identity=HEX` (the compile identity, C3, as 64 hex digits). The two binary records use
`Lean.ModuleUsage.Enc` (`src/Lean/Util/ModuleUsage/Basic.lean`): little-endian integers, varint lengths, names as
`Enc.name` components. Both are canonical: two compiles of the same inputs write the same bytes (G5). The byte order of
each record's fields is in the module documentation of `src/Lean/Util/ModuleUsage/Trace.lean` and `Contrib.lean`;
this section says what each holds.

`.qtrace`, version 2 (magic `QTRC`):

- The header: the module name; the compile identity (32 bytes, from `--qtrace-identity`); the toolchain githash; the
  `runtimeDigest` (C3) measured at the compile's start, or none; `searchFree` and the search loads (below); the trace
  flags (C1), each with its detail; the sealed readers behind the `sealed` flag (`refusedDescriptor.<ext>` names
  included), sorted by `Name.quickLt`, each once, so that traversal order, thread order and duplicates never reach the
  bytes; the question count and the SHA-256 of the question table. The decoder refuses a trace whose question table
  does not match its count or its digest. The header up to the search loads reads alone, from a prefix of the record
  (`Trace.decodeHead?`), as each reuse route reads it.
- `searchFree`: the compile itself writes it, only when it ran with the setup's `importArtsComplete` (C3) and its header
  phase (the process's first `importModules`, which loads the module's imports) found no module through the search
  path. The search loads: each module whose files that phase found through the search path (`findOLean`) because the
  setup's `importArts` named none, sorted by `Name.quickLt`, each once; never beside `searchFree`. Every reuse route
  (decide's keep, Lake's saved trace, its local and remote artifact cache, the store's keep) requires `searchFree` of
  the trace stored with the outputs it would reuse, never of the current setup or COMPILE.json: a result whose compile
  could have loaded an import through the search path, which a library directory of the build can shadow, is reused by
  no route. The self-check (D8) fails a fresh compile with search loads.
- The name table: each name once, sorted by `Name.quickLt`.
- The question table: per question, its kind tag, its key (name ids, then words), its selector (R6), its field, its
  answer digest, and the precision classes (C1) of the sites that asked it: a sorted, duplicate-free, never empty list
  of `exact`, `wholeRead` and `coarsePending` with its kind tag, field tag and slice name, the union over those sites;
  sorted by (tag, key bytes, selector, field), with no duplicate.
- The command table, per command: its index; the digest of its syntax with positions stripped; the digest of its
  starting state, over every replayed field of `Command.State` (`scopes` with their options, `usedQuotCtxts`,
  `nextMacroScope`, `maxRecDepth`, `ngen`, `auxDeclNGen`, and the stateful linters' states by object digest); the
  digest of its ending state over the same fields; its byte range; the flags `positionRead` (it read positions outside
  the rebased paths) and `nonPersistentWrite` (it changed a non-persistent extension's state); the sorted ids of the
  questions it asked; and its local answers (R4): (question id, local part) for each question whose local part is not
  absent for that command.
- The ids of the unattributed questions, those asked outside every command.

The trace holds nothing that varies between two compiles of the same inputs. How a compile was produced is not in it;
the entry (C4) and Lake's build trace hold that.

`.qcontrib`, version 1 (magic `QCTB`):

- The module name; `provenance`: `compiled` when the module's own compile wrote it, `reconstructed` when the toolchain
  build's readback wrote it from the written parts (C3 step 4); `isModule`; `prelude`.
- The direct imports in header order with their flags (`all`, `exported`, `meta`), exactly as Lean's header parse
  gives them, the implicit `Init` pair included. A reconstructed record takes them from the module's source header, never
  from the written imports, which do not tell the implicit `Init` pair from an explicit one.
- The output binding: the SHA-256 of every part an importer loads (`.olean`, `.olean.server`, `.olean.private`,
  `.ir.sig`, `.ir`, the parts of `Lean.ImportArtifacts` in `src/Lean/Setup.lean`). The compile writes each part before
  this record, and writes `.qcontrib` last.
- The seal status: `sealedRead` (its compile read past the seal or was refused a descriptor) with the sealed readers'
  names as in `.qtrace`, and `sealedInternals` (the module is one of the sealed set's internals,
  `Lean.sealedDataReaders`; set for toolchain modules from that static list).
- `complete`: false when the module's recording was incomplete (the `recorderHeap` flag, or digests unavailable). A
  reconstructed record has no sealed-reader names and makes no claim about a recording, which exists only in the
  compiling process; its `complete` means only that the readback read every part and rebuilt every section.
- The views the record holds (R6: `exported` and `private` for a `module` file, `plain` for any other, and `ir` for a
  module with an IR part), each with its `moduleDigest`, the digest of that view's rows and the answer of an `extra`
  question through it. The output binding is in no `moduleDigest`, so writing it after a stamp (C3) changes no answer.
- The sections, each a complete row set per view, sorted by (view, key), each key once per view: `consts` (name,
  kinds byte, digests per field), `namespaces` (name, visibility), `entries`, `scopedEntries`, `modEntries`, `index`
  (entries with discrimination-tree key paths and priorities), `instances`, `code` (rows with their IR selector),
  `spec` (a cross-module specialization cache entry is exported only in the private view), `whole`, `tables` (absent
  when empty, R2), `inits` (rows with their IR selector; absent when none), `header`.
- `byCommand`: per command that set any key, the value-bearing delta: for each key it set in each section and view,
  the new value's digest or a removal mark. R4's local parts are folds of these deltas, per selector. A reconstructed
  record's `byCommand` is empty: only a recompiled module's own deltas are ever read.

A `.qcontrib` is a function of the module's own outputs only: its size grows with the module, never with its closure.

Both decoders refuse a record with a tag or flag byte the format does not define: a question's kind, selector or field,
a trace flag, a view, a visibility, a section, a name component's tag, an option's tag, a flag bit (the record's, an
import's, a command's), an `inits` row's `meta` byte, or a `consts` row's kinds bit other than 1 (kernel constant) and 2
(compiled name). `tests/elab/usageEnumTags.lean` checks each over all 256 byte values.

`.qtimes` is JSON lines, not canonical, read only by measurement: per command, its index, the thread CPU nanoseconds of
its elaboration thread and attributed tasks, and its heartbeats.

## C3. COMPILE.json and the compile identity

COMPILE.json describes one candidate compile as the module's `lean` run gets it:

- the source path and digest, `sha256:<64 hex>:<size>`, and the source name: the file name `lean` is handed, which
  elaboration receives (`getFileName`) and messages carry, in its one spelling: `./` followed by the module's path
  relative to its package's directory, `/`-separated, as Lake passes it (`Module.sourceName`, with `lean` run in the
  package's directory);
- the module's header facts: name and components, `is_module`, `prelude`, `precompile`, and `imports` verbatim;
- the `--setup` file: module name, options, package, plugins, loaded shared libraries, `importArts` and
  `importArtsComplete`. With `importArtsComplete`, `importArts` names every module the compile loads (the transitive
  closure of its imports, the toolchain's modules and `Init`'s implicit import included), each entry
  `{"arts": <parts by level>, "contrib": <.qcontrib>, "origin": "workspace" | "toolchain"}`: a `workspace` entry names
  its files at their build paths, a `toolchain` entry at their paths relative to the toolchain's `lib/lean`, which
  `lean` resolves under its own, so that a setup and COMPILE.json name a toolchain module the same way wherever the
  toolchain is installed. `lean` then loads no module through the search path: one the setup does not name fails the
  compile, naming it. Lake gives every build and `leanir` setup the flag; it lists each toolchain module's imports from
  its `.qcontrib`, else, for a toolchain built without records, from its `.olean`'s header, read only if the
  manifest's exact SHA-256 binds that file, else it gives the setup no flag. COMPILE.json's reader refuses a setup
  without the key `importArtsComplete`, an entry key it does not read, and, with the flag, an entry without its origin;
- `LEAN_PATH`;
- the `lean` flags, as strings;
- the environment variables the compile receives;
- the plugins, each with the initializer symbol `lean` gets for it (`Plugin.initFn?`, `null` when `loadPlugin` derives
  it from the file name), and the loaded shared libraries, by digest, in load order;
- the toolchain: `compilerDigest`, `core_contrib_digest`, `toolchain_githash`, `toolchain_digest`, the release line;
  `core_contrib_digest` is the SHA-256 of the lines `<path>\t<exact SHA-256>\n` of every core module's `.qcontrib`
  (`Init`, `Std`, `Lean` and the modules under them) that the admitted toolchain's manifest lists, in its order
  (`Lake.Usage.coreContribDigest`): the build writes those records after it computes `compilerDigest`, which therefore
  does not hold them;
- `runtimeDigest`, from `lean --runtime-digest` run in the runtime that runs the compile (Lake: the local machine; Buck:
  an action in the compile worker image, keyed by that image's digest);
- `contrib_digests`: the SHA-256 of each closure module's `.qcontrib` as its producer recorded it (Lake: the entry of a
  kept module, the Lake trace of a freshly compiled one; Buck: bound in `importArts`; a toolchain module: the
  manifest's exact projection of `lib/lean/<module>.qcontrib`, and none for a toolchain module without a record). C5
  step 3 checks them; the identity leaves them out.

Lake writes it from its build; Buck writes it from `rules/lean/library.bzl` `_module_actions` and the module's
OneGraph record (C6).

The compile identity is the SHA-256 of canonical JSON (keys sorted, no whitespace) of: `v` 2; the module name
components; the source digest; the source name; `compilerDigest`; `coreContribDigest`; `runtimeDigest`; `is_module`;
`prelude`; the imports
verbatim (order, repeats and the implicit `Init` pair kept); the options; the setup's `package`, which prefixes the
native symbols of the module's C output; the digests of plugins and loaded shared libraries in load order, each plugin
with its effective initializer symbol (`Lean.pluginInitFnName`: one library can export two initializers with different
effects); the `lean` flags with output paths replaced by their kind; the environment variables except `LEAN_PATH` and
`PATH`, and with the toolchain's `lib/lean` entry dropped from `LD_LIBRARY_PATH`; the platform; and the record format
versions. It leaves out every import's files and digests (`contrib_digests` included), the setup's `importArts` and
`importArtsComplete` (whether a compile loaded through the search path is its trace's to say, `searchFree`, C2),
`LEAN_PATH`, the working directory and every machine path, and the githash and the release name. One function computes
it: `Lake.Usage.compileIdentity`.

The githash and the release name can stay out because the `.olean` header stamps the first 40 hex digits of
`compilerDigest`, not the githash. Every toolchain binary carries a 40-byte stamp after the marker
`LEAN_OLEAN_STAMP_V1:` (`lean_olean_stamp_record`, `src/library/toolchain_digest.cpp`); the toolchain build writes
the `compilerDigest` prefix there and into every core `.olean` header. `lean` writes headers with that stamp and, under
`LEAN_CHECK_OLEAN_VERSION`, refuses an `.olean` with another, so an entry that the identity admits carries the stamp
that its importers' `lean` expects.

The order of the plugins and shared libraries in a setup file (`ModuleSetup.plugins`, `dynlibs`) is the same on every
machine. Lake takes a library's modules glob by glob, each glob's submodules in module-name order
(`LeanLib.getModuleArray`), never in the order in which a directory lists its entries, which the filesystem chooses.
That order decides the order of a library shared library's dependencies. Test: `tests/lake/tests/libraryModuleOrder`.

`compilerDigest` is the SHA-256 of a canonical manifest of (path, SHA-256 of normalized bytes) over the built
toolchain's compiler, the identity projection:

- `bin/lean`;
- every shared library that `bin/lean` loads from inside the toolchain directory, as the dynamic loader resolves them;
- the core modules' outputs that a compile loads (`lib/lean/{Init,Std,Lean}/**`: the `.olean` parts, `.ir`, `.ir.sig`).

Normalization zeroes, in a file that starts with the `.olean` header, its 40-byte stamp field (bytes 40 to 80); and in
a binary (ELF, `ar`, Mach-O or PE), every occurrence of the build's 40-hex githash, the 40 bytes after each
`LEAN_OLEAN_STAMP_V1:` marker, and the identifier the linker derives from the bytes it wrote, githash included (an ELF
file's GNU build-id note, a Mach-O file's `LC_UUID`). So stamping does not move the digest, and neither does a commit
that changes no compiler byte. The build fixes `SOURCE_DATE_EPOCH` for CaDiCaL, which `libleanshared` links and which
otherwise puts its build date and time into it (root `CMakeLists.txt`), and maps the source and build directories to
fixed names in every C++ compile (`-ffile-prefix-map`, `src/CMakeLists.txt`), so a build at another path writes the same
bytes (`__FILE__` in `lean_always_assert`). Not in the identity projection: core `.qcontrib`
files, the file `lib/lean/compiler-digest` that holds the digest, and anything of Lake (`bin/lake`,
`lib/lean/Lake/**`, Lake's libraries). A change only to Lake, in `src/lake` or in the generated Lake code of `stage0`,
changes none of the hashed bytes and so moves no key. Build dependencies chosen outside the source tree (the LLVM
archive, the flake's GMP, libuv, OpenSSL and sysroot), every part of `stage0`, the version description
(`LEAN_SPECIAL_VERSION_DESC`) and the manual root compiled from it are bound by their effect on the hashed bytes. Two
builds of one commit must give one digest: a nondeterministic byte costs keys, never soundness.
`lean --compiler-digest` prints the digest. One implementation computes it, `script/usage/compiler-digest.py`, which
the toolchain build runs.

`lib/lean/compiler-digest.manifest` lists every file of the toolchain directory except itself, each with (a) its
normalized SHA-256, or `null` when the file is not in the identity projection, and (b) its exact SHA-256; its byte
format is in the section "Manifest format" below. Projection (a) alone enters `compilerDigest`. Projection (b), the
verification projection, covers every file, core `.qcontrib` files and Lake included; toolchain admission and C5
step 3 read only (b).

The toolchain build makes the digest, the stamp and the bindings in this order, which has no cycle:

1. Build the toolchain.
2. Compute `compilerDigest` over the normalized bytes, and write `lib/lean/compiler-digest`.
3. Stamp the digest's first 40 hex digits into every stamp field.
4. For every toolchain module, run stage 1's `lean` over the module's stamped written parts and its source header, and
   write its `reconstructed` `.qcontrib` (C2) with the shared item function (R2), an empty `byCommand`, and its output
   binding from the stamped files' exact SHA-256. The core libraries are compiled by stage 0's `lean`, which writes no
   contribution record. The `.qcontrib` files stay out of `compilerDigest`, and `moduleDigest` leaves the binding out.
5. Write the manifest's exact projection over the final tree. Then check that every core binding matches its stamped
   files, that `lean --verify-toolchain` passes against the published manifest, and that `compilerDigest` recomputed
   from the stamped tree is unchanged.

A user module's compile reads the digest from `lib/lean/compiler-digest`, stamps its own header, and writes its
`.qcontrib` last, so its binding covers its final bytes; no user file is in the digest.

`runtimeDigest` binds what runs the compile from outside the toolchain: the SHA-256 of a manifest of (path, exact
SHA-256) of every file-backed mapping in the `lean` process at startup, before the frontend runs, that lies outside the
toolchain directory: the dynamic loader, every shared object, and mapped data such as the locale archive. Each file is
hashed through a descriptor opened by its path whose file is the mapped object. The kernel names a mapping by the
device and inode of the file it maps; on overlayfs, as in most containers, those are the underlying file's, and `fstat`
through the overlay gives others. So when `fstat` does not give the mapping's device and inode, `lean` maps the opened
file once more (one page) and compares the device and inode that `/proc/self/maps` gives that mapping (`open_matched`,
`src/runtime/runtime_digest.cpp`). A mapping that matches no file at its path (one whose file was removed or replaced
since it was mapped) makes the compile uncacheable (`uncacheable:runtime`). Every startup hashes again;
there is no on-disk cache. A cache, if one is added, must key by (path, device, inode, size, mtime, ctime), the stamp
of `read_state` in `src/runtime/io.cpp`, which `cp -p`, `tar` and `rsync -t` cannot fake. `lean --runtime-digest`
prints the value; every compile writes the value it measured into the `.qtrace` header, and `decide` refuses
(`binding`) an entry whose trace's value is not its identity's. It binds the bytes that actually run on any machine (a
developer box, a pod, a Buck worker), lets machines with identical host libraries share entries, and moves no key when
an image changes a package that no compile maps.

The module's key binds the same runtime (plan task 4.21). A Lake cache restore is a mapping found by input hash and a
trace replay a saved trace with that hash; neither runs the identity's check, so Lake mixes the runtime digest that the
module's compile identity uses into every module's trace and so into its input hash, compiled and kept modules alike
(`Lake.localRuntimeDigest`, which the identity takes too). The runtime joins the build's start pin: its first
measurement in the build, per `lean` and compile environment, is pinned (`UsageContext.runtimes`), and every check of
the build (each checkpoint and the final one, `Lake.commitCheckpoint`) measures it again. A runtime replaced during the
build (the same paths and environment, other bytes) fails the check as a toolchain replacement does: the segment does
not commit, and the build fails naming the runtime. Where the runtime cannot be measured, the key holds a value no other
Lake process has: no saved trace or cache entry matches it, the module compiles (the log names why), and the build
publishes nothing for it: no Lake cache mapping, remote cache queue line, `-o` entry, store blob or store entry
(`Module.recordEntry` and `Module.storeQTrace` refuse first, since the self-check does not look at the runtime). The
interface for a runtime chosen after the module's setup: the input hash is a function of the runtime digest,
`Lake.ModulePreSetup.withRuntime` (src/lake/Lake/Build/Infos.lean), which computes the module's trace and local trace
again from the runtime-free traces of its setup (`traceNoRuntime`, `localNoRuntime`) and its read record's trace.
`Module.recFetchPreSetup` calls it for the local runtime; a fallback from a service's pinned runtime to a local compile
calls it again with the local runtime and sets the job's trace to the result before any restore or publication. Rows:
`usageToolchainControls` row `runtimekey` (a build on R1, then R2, neither replays nor restores R1's results; R1 again
restores); `buildCommit` row `runtime` (R1 then R2 within one Lake process fails the build naming the runtime);
`remoteCachePush` case `case_push_unmeasured` (a failed probe: no mapping, queue line, `-o` entry or store entry; the
same build with the probe working publishes each).

What loads after startup is bound when it loads:

- After every `lean_dynlib_load` (a plugin or dynamic library, `src/library/dynlib.cpp`), `lean` reads
  `/proc/self/maps` again and records every newly mapped file-backed object, the requested library and each dependency
  the loader pulled in, as a `dlopen` observation with its exact bytes (matched to its file as at startup), so the
  decision checks each one again. An object that cannot be matched makes the compile uncacheable.
- At the end of the compile the writer reads the maps once more. A mapping that appeared without a recorded load (an
  object the C library loads lazily, such as `libgcc_s` for a backtrace) is bound the same way; a startup mapping whose
  stamp changed during the compile makes the compile uncacheable.
- The toolchain's own files are admitted once per build, before any reuse (next paragraph).

These observations are rows of the read record (`Lean.ModuleUsage.loadedObjects`, merged by `Lean.ReadRecord.write`):
`[path, "dlopen", "c", state, dev, ino, "0", "<count>:<FNV-1a 64>"]` for an object read whole, and
`[path, "mapping", "c", "unmatched", "", "", "0", ""]` for one that matched no file. Lake keys a `dlopen` row with
its bytes by the check `bytes:<count>:<fnv>` of that file (locally only); a `mapping` row gives no key.

The loader finds a library a load pulls in (`DT_NEEDED`) by a search, so the record binds the search too, not only the
file it found: a library put earlier on the search path would be loaded by a fresh compile. For each name a new object
needs with no directory part, unless an object loaded before has that `DT_SONAME` (the loader then takes it without a
search), `lean` walks the places the loader looks, in its order (glibc's `open_path`): each directory of the needing
object's search list (`dlinfo` `RTLD_DI_SERINFO`: its and its loaders' `DT_RPATH`, `LD_LIBRARY_PATH`, its
`DT_RUNPATH`, the system's), first the directory's `glibc-hwcaps` subdirectory (absent, or its entries and each
entry's candidate), then the directory's own candidate, and the loader's cache (`/etc/ld.so.cache`) before the system's
directories; it stops after the directory where a loaded object's file is. Each place is a row
`[path, "dlsearch", "c", state, dev, ino, "0", read]`: `absent`; `list:<names>` for a `glibc-hwcaps` directory; a
directory's kind; a file with all its bytes. Every new object's file is also bound at the path the loader opened it by.
A search that cannot be bound is a row `[name, "dlsearch", "c", "unbound", "", "", "0", ""]`: a file the loader passed
over before that directory, a loader that does not describe its search, a glibc before 2.37 (which also searches the
legacy hardware-capability subdirectories). An object no search explains (loaded by code the record does not see) has
its search bound from every loaded object, by its file name and its `DT_SONAME`. Lake keys each bound row locally with a
check of what it saw (`Lake.searchCheck`: `absent`, `names:`, `kind:`, `bytes:`); an `unbound` row, and every
`dlsearch` row on the build service, gives no key. Test: `tests/lake/tests/dynlibSearch` (a library put in an earlier
`RUNPATH` directory recompiles the module; one put in a later directory, or another name in the earlier one, keeps it).

The native code of imports (D22). A compile loads what upstream Lake loads: the module shared library
(`Module.dynlib`) of each precompiled import of its own library, and the whole shared library (`LeanLib.shared`) of
each other library in its native closure (`UsagePlan.importLibs`, `Module.fetchImportLibs`), with their dependencies
(`moreLinkLibs`, the package's external libraries, the libraries a whole library links), each after its dependencies
(`mkLoadOrder`). Loading a whole library runs the initializers of every module in it, which can register options,
linters, attributes, extensions and parsers that the compile reads without importing their modules (a plain file's
`set_option linter.unreachableTactic` works because a precompiled import's package depends on Batteries, whose whole
library registers it). So the module's Lake trace holds the bytes of every library it loads, dependencies included, in
load order (`loadedLibsTrace`), its COMPILE.json the digest of each (`ModulePreSetup.libFiles`), and the `dlopen`
observations bind them again: an edit to any module of a loaded library, inside the import closure or not, makes the
importer compile. Tests: `tests/lake/tests/usageImportedOption` (`plugin_only`, `plugin_only_iris`) and `usageFaults`
slice `s9`.

Toolchain admission, before every reuse route. `lean --verify-toolchain` hashes every file the manifest lists against
the manifest's exact projection, checks that `lib/lean/compiler-digest` holds the manifest's digest, and writes
`lib/lean/compiler-digest.verified` (format 2) with each file's stamp while it was read, and on the manifest's line
the SHA-256 of the manifest's bytes it read once, its stamp unchanged across the read. Once, when a build starts, Lake
calls `Lean.Toolchain.admitPinned root fallback`, with `fallback` = `<Lake cache>/usage/toolchain-verified`: the build's
one admission (`UsageContext.start`). It takes the toolchain's own `.verified` file, else the file
`<fallback>/<hash of the toolchain's real path>.verified`; when neither was written after the manifest (a new install:
`make install` leaves `.verified` out), it verifies the toolchain first and writes its own file, or the fallback file
when its own cannot be written (a read-only install). Then it compares the current stamp of every listed file, and of
the manifest, with that file, and reads the manifest once (below). It returns a `Pin` (private constructor, only
`admitPinned` makes one): the root, the digest, the `.verified` text it compared against, and that manifest. A mismatch
turns off every reuse route for that build (Lake's trace reuse, a cache restore, the service's action cache, `decide`):
each stale module compiles, with the rule `toolchain-unverified` naming the first file that differs; such a build
commits and publishes nothing, so its results are local only and never reusable, and it does not fail for that. Every
later check of the build (`commitCheckpoint`) compares the toolchain with the pin (`Lean.Toolchain.admitAgainst`), never
with a `.verified` file written since (PC14 r9-r11, "The build's commit" below). A file edited
after verification is not verified again: the toolchain stays unverified until `lean --verify-toolchain` runs, as an
install does. A configure of the toolchain's build writes a file of the toolchain only when its bytes change
(`lean_toolchain_copy`, `lean_toolchain_configure` in `src/CMakeLists.txt`): `file(COPY)` and `configure_file` set an
unchanged file's mode at every configure, which moves its status-change time, so a configure with no build (a fast-loop
try with only tests, a developer's `cmake` rerun) would leave the toolchain unadmitted. Test:
`tests/lake/tests/compilerDigest` admits the toolchain as its build verified it, reruns `cmake $BUILD_DIR`, and admits it
again. A copy of a toolchain (`cp -a`, `tar`) gets new inodes, so it must be verified after it is copied; a
hard link to a toolchain file moves that file's status-change time, so a hard-linked copy unverifies the toolchain it
links. Buck runs the same comparison in an admission action whose output every decision action takes; a failure makes
every decision `compile`.

Admission for decisions. A decision takes a toolchain admission and refuses without one. `Lake.Usage.decide`'s first
argument is `Except (FilePath × String) Admission`, and `Admission`'s constructor is private to
src/lake/Lake/Build/Usage/Store.lean: only `Admission.ofStart` makes one, from the `Pin` of the one admission
(`Lean.Toolchain.admitPinned`), which compares the stamp of every file `compiler-digest.verified` lists, the manifest
included, with that file (verifying the toolchain first when no `.verified` file of format 2 is newer than the
manifest). Then `admitText` reads the manifest's bytes once, requires the SHA-256 the `.verified` file binds for them
(the bytes verification read), and returns the manifest parsed from those bytes. The `Admission` holds the pinned root
and that manifest's exact projection, and nothing reads the manifest again, the build's toolchain traces included
(`toolchainTraces` takes the pinned manifest): a manifest replaced between the stamp comparison and the read is refused
(`toolchain-unverified`, naming the manifest), never taken, also by a standalone `lake decide`, which has no later
check. Row (`usageContracts`): the shipped `lake decide`, held from outside the binary by an `LD_PRELOAD` interposer
(`hold.c`) at its first open of the manifest, which admission makes only to read its bytes after the stamp comparison
(the row first checks with `ldd` that `lake` loads the C library dynamically); the fixture toolchain's manifest is
replaced while it is held, and the decision is `toolchain-unverified`. Controls: unheld, and held and released with no
replacement, the decision gets past admission. The mutant `linux-2693/s1-mutant-admit-reopen` reads the manifest
without binding it to the verification's SHA-256 and fails the row. Two conditions follow:

1. Admission and decision use one bound manifest. `checkClosure` (C5 step 3) and the answerer's outside projection
   read `Admission.exact?`, never another read of the manifest. A toolchain module's record must have the SHA-256 that
   manifest lists, besides its producer digest in COMPILE.json. `decide` refuses with `toolchain-unverified` when the
   compile's `toolchain_root` is not the admitted root, so a COMPILE.json cannot point the decision at a toolchain other
   than the one admitted.
2. Every caller admits first, since none can decide without an `Admission`:
   - Lake's build: `Lake.usageAdmitted` (src/lake/Lake/Build/Module.lean) gives the build's one admission
     (`UsageContext.start`, made when the build context is made) as an `Admission`. It hands that admission to every
     decision (`Module.usageDecision`) and every self-check (`Module.recordEntry`, through `SelfCheck.run`, which
     refuses in the same way). Every reuse route asks
     `usageAdmission` before it reuses anything: the saved trace (`usableTrace`), the artifact cache
     (`fetchFromCache?`) and the build service.
   - `lake explain` decides through `Module.usageDecision`, so it admits the same way.
   - `lake decide` (src/lake/Lake/CLI/Usage.lean, `decideCli`) admits the COMPILE.json's `toolchain_root` itself, once
     (`admitPinned`, `Admission.ofStart`), with `<store>/../toolchain-verified` as the fallback.
   - Buck's decision action runs `lake decide`, so it admits as well. Its admission action (C3) stays the gate that
     every decision action takes.
   Rows: `usageAnswer`'s "a toolchain that is not admitted" (the manifest edited after its verification) and "an
   admission of another toolchain" each refuse an entry that otherwise keeps, with `toolchain-unverified`.
   `usageContracts`' `lake decide` row gets `toolchain-unverified` for a COMPILE.json whose toolchain has no manifest.

The decision checks no toolchain part's bytes (C5 step 3): the admission binds them, through the stamp of every file the
manifest lists, and C2's write discipline keeps them, the toolchain installation being inside it, each manifest-listed
file's resolved target included: its installers (the toolchain build's install, and `compiler-digest.py build`, which
stamps each file through a temporary file it creates exclusively beside it and renames over it; a copy or extraction
into a new directory) and Lake's toolchain copies preserve published inodes. PC14 r9's build-start snapshot and durable
commit record are the defense in depth against a swap after admission.

The build's commit (PC14 r9-r11). The toolchain's writers are trusted and replace a file by a rename, never in place;
a writer that swaps installation files and restores them during a build is outside the model. The pin and the
checkpoints find the accidental case, a toolchain replaced or updated while a build runs; they do not find a swap from
A to B and back to A within one ctime tick on a file system without multigrain timestamps. Each build has an id, 128
random bits its process makes (`Lake.Internal.beginBuildCommit`), and numbered segments. A result's trace is tagged
with the id and the open segment when the result finishes (`BuildMetadata.writeFile`, `tagTraceWrite`). A checkpoint
(`Lake.commitCheckpoint`, every 60 seconds and once when the jobs end) takes the queued publications, freezes the
segment, and checks the toolchain against the pin (`Lean.Toolchain.admitAgainst`); when it passes, it writes the
record `<Lake cache>/builds/<id>` through a file renamed into place, then the publications (Lake cache mappings, remote
cache queue lines and the start of `lake cache push`, store entries). A failed check fails the build at its end
(`Lake.settleBuild`): the traces of segments no record covers are deleted, the queued publications are aborted (a held
claim is marked `failed`). A trace counts (`Lake.traceCommitted`) when its build's record covers its segment, when its
build is this process's running one, or when it is a restore's (`{"restored": true}`: a restore of a mapping of the
current namespace, or of an archive such a mapping names). A build directory's `.ltar` counts by its sidecar
`<module>.ltar.commit` (commit, input hash, the archive's digest, `Module.ltarCommit?`); `Module.packLtar` packs only
a result whose trace counts. Mappings of an older namespace are never read: `CacheOutput.schemaVersion` and
`CacheMap.schemaVersion` are `2026-12-24`, `remoteCacheScope` is `v2/…`, `entryVersion` is 2; so the first build after
the change builds everything once. A toolchain not admitted at the start commits and publishes nothing; its results are
local only and its build does not fail for that. Rows: `tests/lake/tests/buildCommit` (kill, archive, sidecar,
caches), `toolchainTrace` (ldswap, leanswap, consistent, inplace, linktarget, helper, checkpoint), `cache` (a pre-r11
mapping, an old outputs header), `remoteCacheRead` (`case_read_old_namespace`), `usageToolchainControls` (entryv1,
startadmission).

Lake's shared library on Linux is found by the loader, not preloaded. Lake and Buck put the toolchain's `lib/lean` on
the compile's `LD_LIBRARY_PATH`, so a plugin and its whole dependency chain (A, then B, then `libLake_shared`) load
natively, and the post-load maps check binds `libLake_shared` by its exact bytes exactly when it loads. Without that
entry a library linked against `libLake_shared` with `--as-needed` cannot find it: `bin/lean`'s `DT_RUNPATH` does not
apply to a loaded library's own dependencies. The identity drops that one `LD_LIBRARY_PATH` entry, whose content the
manifest and the load checks bind, and keeps any other. A compile-time read of the variable's value
(`getenv LD_LIBRARY_PATH`, or an `environ` read, which exposes it) makes the compile uncacheable (`uncacheable:io`):
`LD_LIBRARY_PATH` is not in `Lake.keyedEnvNames`, so `Lake.ModuleReads.classify` never keys it, and the read record
stores no environment value. macOS keeps the preload of `libLake_shared`, which runs its initializers there, and binds
it as a plugin.

A module's Lake trace holds the toolchain's stamp (`BuildContext.leanTrace`, the first 40 hex digits of
`compilerDigest`), which covers the compiler and `Init`, `Std` and `Lean`, and nothing of Lake. The import traces of
a module that imports a toolchain module outside the compiler (`Lake`, `LeanChecker`, `LeanExport`, `LeanIR`, `Leanc`
and their submodules) also hold one hash of the manifest's exact SHA-256 of every such module file that an import loads
(`.olean`, `.olean.server`, `.olean.private`, `.ir.sig`, `.ir`; `Lake.toolchainModulesTrace`,
`Lake.addToolchainImport`), and every importer takes it transitively. So a change only to Lake keeps the trace of a
module whose closure imports only the compiler's modules, and moves the trace of one that imports Lake. Test:
`tests/lake/tests/toolchainTrace`.

A compile's read record (`lean --reads`) holds every observation of the file system and the machine. Lake keys an
observation only when the module's key determines its result, or a check of the file can tell it again
(`Lake.ReadCheck`: `path`, `op`, `expect`, where `expect` is `absent`, `kind:<kind>`, `bytes:<count>:<fnv>`,
`prefix:<count>:<fnv>`, `sha256:<hex>` or `names:<n1/n2/…>`). Under the toolchain, only the import loader's own
loads (phase `h`) of files the manifest lists are keyed by the toolchain's identity, and the record's writer leaves
them out (`Lean.ReadRecord.filterEntries`); a read of a toolchain file by compile-time code gets a check of its
bytes. A compile-phase load of an import artifact is never keyed: the key holds the import's answers to the compile's
questions, not its bytes. A socket operation (`tcp`, `udp`), a query of the machine's state (`system`), and an object
mapped after startup that matched no file give no key. The module's record (`reads.json`, format 3,
`Lake.ModuleReads`) carries the checks that no file Lake hashes covers (`ModuleReads.checks`: toolchain files read by
compile-time code, and objects the loader mapped that Lake did not hand the compile), and `ModuleReads.trace?` makes
them on Lake's trace route: a check that fails gives the module a trace no build has. A compile with such checks gets
no Lake cache mapping, since a restore by key cannot make them first. The store's entry holds every check, rooted
(`ws:<rel>`, `tc:<rel>`), as `{"v": 1, "checks": [[path, op, expect], …]}` in canonical order
(`ReadCheck.toJsonSet`), and the decision makes them again before a keep; a keep writes them back into the module's
`reads.json`, so that the trace route makes them on later builds.

Every input that can change a compile's output, how it is bound, and the check that fails if it is not. A
toolchain-build control is a check run across two toolchain builds, not a test file. A Lake-only pair is two toolchain
builds whose sources differ only in `src/lake`.

| Input | Bound by | Check that fails if it is not bound |
| --- | --- | --- |
| `bin/lean` | `compilerDigest`, normalized bytes | toolchain-build control: a configure that changes only the version description gives another digest; one commit built twice gives one |
| shared libraries in the toolchain (`libleanshared`, the copied GMP, libuv, OpenSSL) | `compilerDigest`, normalized bytes | `tests/lake/tests/compilerDigest`: two payloads at one path give two digests; toolchain-build control: two LLVM archives give two |
| host shared libraries, the dynamic loader and other mapped host files | `runtimeDigest`: the exact bytes of each file matched to its mapping, hashed at every startup | toolchain-build control: an interposed `libm.so.6` with the same name and version and a different `scalbn` gives another identity; library bytes changed in place with path, inode, size and mtime kept give another digest |
| objects mapped after startup (a plugin's dependencies, objects the C library loads lazily) | a `dlopen` observation with exact bytes after every load, and the writer's end-of-compile sweep | toolchain-build control: plugin A unchanged and its dependency B changed, same environment: the entry is not kept |
| the toolchain directory after install (a file edited in place) | the build's admission check of every file's stamp against `compiler-digest.verified`, before any reuse route | toolchain-build control: in a warm workspace, a core `.olean` edited in place with its `.qcontrib` kept, then a rebuild of unchanged sources: nothing is reused (`toolchain-unverified`); `bin/lean` replaced with `cp -p`: the same |
| Lake's shared library | found by the loader through the toolchain's `lib/lean` on `LD_LIBRARY_PATH`; bound by the post-load `dlopen` observation of its exact bytes when it loads | toolchain-build control, across a Lake-only pair: plugin A → B → `libLake_shared`: same identity, not kept; its twin A → B without Lake: same identity, kept |
| core module outputs (`.olean` parts, `.ir`, `.ir.sig`) | `compilerDigest`, stamp fields zeroed | `tests/lake/tests/compilerDigest`: a core body change gives another digest, a stamp-only change the same, and the five-step order passes |
| the `.qcontrib` of every closure module | its output binding to the stamped files, and its own SHA-256 against its producer's record (C5 step 3); a toolchain module's also by its exact SHA-256 in the identity (`coreContribDigest`, for `Init`, `Std` and `Lean`) or in every answer (the outside mix, R2, for every other toolchain module) | `usageFaults`: a stale contribution gives `binding`, and an edited contribution with an intact output binding gives `binding`; `tests/lake/tests/usageToolchainControls` rows `corerecord` and `outsiderecord`: a toolchain copy whose core or Lake record was edited with its manifest line is admitted and keeps nothing; toolchain-build control: the core binding check after stamping passes |
| `stage0`, build dependencies chosen outside the tree, the version description, the manual root | their effect on the hashed bytes | toolchain-build control: a `stage0` change only to generated Lake code gives the same digest; a `stage0` change that changes the compiler gives another; a change only to the version description gives another |
| the githash | `toolchainInfo` on every compile-time read (C1 row 23) | `usageContracts`: a trace whose command read `Lean.githash` compiles when `toolchain_githash` changes with the same `compilerDigest`, and its twin keeps; toolchain-build control: a native githash reader recompiles across a Lake-only pair |
| raw reads of toolchain files by compile-time code | exact-byte `io` checks | toolchain-build control: a command that exports the SHA-256 of `IO.FS.readBinFile "bin/lean"` recompiles across a Lake-only pair; read-record cases: a read of `lib/lean/Lake/Version.olean` gets an `io` check |
| imported data of every closure module, toolchain modules included | C1 questions and the closure binding (C5 step 3) | `usageFaults` (G1) |
| Lake (`bin/lake`, `lib/lean/Lake/**`) | not in the digest; imports of Lake modules are questions, whose answers mix the outside digest (R2); raw reads are `io` checks; its shared library as above; the trace writer's read of the manifest for the outside digest is the writer's, not the compile's (`Lean.ReadRecord.mark` ends the read record before the records' writers), so an importer of a Lake module has a key | toolchain-build control: a change only to `src/lake` and a change only to generated Lake code in `stage0` keep the digest; `tests/lake/tests/usageToolchainControls` row `lakeimport`: an importer of `Lake.Util.Error` keeps after an unrelated edit |
| a compile-time read of `LD_LIBRARY_PATH`'s value | never keyed: the compile is uncacheable | toolchain-build control: under two install prefixes, a command that logs `IO.getEnv "LD_LIBRARY_PATH"` compiles each time; its twin that does not read it keeps |
| environment variables the compile receives (`LEAN_MANUAL_ROOT`, `LD_PRELOAD` and `LD_LIBRARY_PATH` included) | the identity, and the mapped objects they cause in `runtimeDigest` | `usageContracts`: changing one variable's value changes the identity |
| plugins and loaded shared libraries | their digests in the identity; later `dlopen` calls in the read record | `usageContracts`: a plugin's bytes change the identity |
| native code of imports (precompiled modules and the workspace modules they call) | the module shared library of each closure module and each closure library's foreign-object shared library, by digest in the identity, in the module's Lake trace (`loadedLibsTrace`) and by `dlopen` observation; no whole-library shared library is loaded | `usageFaults` slice `s9`: a closure module's body changes: the importer compiles; only a module of the same library outside the closure changes: the importer keeps, equals a clean build, and its identity is unchanged; a foreign object's provider of a called extern changes: the importer compiles; a mutant without the library digests and `dlopen` observations keeps wrongly |
| files, sockets, processes and the environment read during elaboration | the read record (`io` checks, or uncacheable) | the read-record cases and the seal rows |
| the native compiler, linker and archiver, and the toolchain's headers and libraries that a native compile or link reads | locally, the exact SHA-256 that the manifest lists for each file of the toolchain's native-tool bundle outside `compilerDigest` (`Lake.ToolchainTraces.nativeCompile`, `nativeLink`: `include/`, `bin/` but Lean's own programs, `libexec/`, `lib/` outside `lib/lean/`, and for a link `lib/lean/`'s libraries), which admission checks, from the manifest the build's one admission read (members: the listed files' resolved targets); the compiler's identity (`Lake.addCcTrace`) and the linker's (`Lake.addLinkerTrace`): the driver's version text and bytes, and the bytes and arguments of every program and plugin of the commands that its `-###` output prints (with its specs and configuration files applied; only the probe's temporary and working-directory paths, a link's stand-in input and the toolchain's directory normalized, `Lake.normalizeProbeArgs`), and for `gcc`'s `collect2` every linker it can run; the archiver's bytes (`Lake.addArchiverTrace`). A driver or tool whose file Lake cannot tell fails the build. A step reuses its output only when every tool it runs is a file of the toolchain's bundle inside the toolchain's directory (`Lake.Internal.nativeReuse`): any other tool (`LEAN_CC`, `LEAN_AR`, `buildO`'s `"cc"`, a wrapper) builds on every build, the reason in the log, and `--no-build` fails. No package is exempt: Lean's own stage build, whose C compiler is not in the previous stage's bundle, builds its C objects on every build (2,640 jobs, 4,039 s summed, about 2 minutes at full width, on the fast loop's 32 CPUs). Every local result of the build carries its build's tag and counts only after a commit record whose check against the build-start pin passed; a restore of a mapping of the current namespace counts at once; a local archive counts by the commit beside it ("The build's commit" above). On the build service, the toolchain image's digest, which the action key holds, with the service's `CC`, `PATH` and sysroot (`Lake.RemoteSession.mixNativeTools`), which binds the tools when every tool the action runs is in the image; a file that the fallback `local` builds has the local trace instead, computed before any replay or restore (`Lake.NativeAction.fetch`) | `tests/lake/tests/toolchainTrace` (the toolchain bundles LLVM's clang, ld.lld and llvm-ar, `-DLEAN_LLVM_BUNDLE_ROOT`): a precompiled library and a `lean_exe` reuse on a build with nothing changed; only the bundled `clang`, `ld.lld`, `llvm-ar`, `lean.h` or `libexec/…/lto1` changed: the steps build again; a `--config=` file changing only a linker flag: the library links again, its objects replay; a `moreLeancArgs` flag changed: the objects compile again; a copy of the workspace at another path with another temporary directory records the same identities; a wrapper compiler, then only its child changed, and a `LEAN_AR` script: built every time, the reason named; `cc` with no `PATH`: the build fails; a package named `lean4` with `bootstrap`, `LAKE_LEAN_TOOLCHAIN_BUILD=1` and the wrapper builds its objects again on a build with nothing changed, the reason named, and its library holds the bytes a changed child built; the commit rows: `ld.lld` or `lean` replaced, a consistent replacement verified again, `ld.lld` written in place, a `bin/clang` link whose target is replaced, each during a held build: the build fails naming the file and nothing stays reusable; a helper beside the bundled clang never reuses; a result finishing across a checkpoint is not reusable while the one before it is. `tests/lake/tests/buildCommit` (a killed build, its archive, the sidecar's bindings, a cache copied without `builds/`). `tests/lake/tests/remoteExec` group `nativetools`: an image with only `cc`, or only `ld.lld`, replaced: the action runs again on the service; NT3: the fallback `local` reuses with the bundled compiler, never with a wrapper, and once the service answers both run there with its record. `tests/lake/tests/ccIdentity`: `--no-build` fails with fake drivers outside the bundle, and the input hashes follow the compiler, its macros, its assembler and weak arguments. Lean's stage build (stage 2, built by stage 1's Lake): a build with nothing changed compiles its C objects again, the reason named |
| `leanir`, which generates the code of a module with `compiler.postponeCompile` | the exact SHA-256 of `bin/leanir`, of the `LeanIR` modules' files and of the toolchain's shared libraries it loads but Lake's (`Lake.ToolchainTraces.leanir`), with the host runtime (`lean --runtime-digest`), in the trace of the module (so in its Lake cache entry and archive) and of its `leanir` step, which also holds the toolchain's stamp and the module's options and package (`Lake.leanirTrace`, `Lake.Module.recBuildIRArts`) | `tests/lake/tests/toolchainTrace`: only `bin/leanir`, or only `lib/lean/LeanIR.olean`, replaced: the postponed module's code is generated again, and a module that does not postpone replays by its trace |
| clocks, randomness, process identity, resource use, timers, signals | no question records them | none: a keep gives a result that a fresh compile could also have given |

In the table, `usageContracts` is `tests/lake/tests/usageContracts` and `usageFaults` is `tests/lake/tests/usageFaults`.

## Manifest format

`lib/lean/compiler-digest` holds `compilerDigest`: 64 lowercase hex digits and a newline, nothing else.

`lib/lean/compiler-digest.manifest`, UTF-8, `\n` line ends, a final newline:

    lean-compiler-digest-manifest 1
    githash\t<40 hex, the githash the normalization zeroed in binaries, or ->
    digest\t<64 hex, compilerDigest>
    <normalized SHA-256, 64 hex, or null>\t<exact SHA-256, 64 hex>\t<path>
    …

one line per file of the toolchain directory, sorted by the path's bytes, paths `/`-separated under the root. The
files are what `make install` copies under `bin/`, `lib/`, `include/` and `share/`, less the manifest itself and the
`.verified` file. `compilerDigest` is the SHA-256 of `lean-compiler-digest 1\n` followed by `<path>\t<normalized>\n`
for each file of the identity projection, in the manifest's order. A reader refuses another first line, a line out of
order, a repeated path, or a missing `githash` or `digest` line (`Lean.Toolchain.Manifest.parse`,
`script/usage/compiler-digest.py`). `script/usage/compiler-digest.py check ROOT` recomputes the digest from the
toolchain alone and checks every exact SHA-256, every stamp, every core `.qcontrib` binding, and that
`lib/lean/usage-slices.json` holds what `bin/lean --usage-slices` prints.

`lib/lean/usage-slices.json` (the slice manifest): the slices of the plan whose code is in `bin/lean`, a JSON array of
their names, sorted, on one line with a final newline (`[]` for a toolchain of slice 1 alone). Each slice that changes
`lean` registers itself with one line in the module that defines its recorders,
`builtin_initialize Lean.ModuleUsage.registerUsageSlice `<slice>``; `lean --usage-slices` prints the registry; the
toolchain build writes its output to the file before the manifest, which lists the file with its exact SHA-256, so
admission covers it. The accessor census (`tests/elab/usageAccessorCensus.lean`) reads the registry: a registered
slice must have a row of recorders there with a call site each, and no recorder of an unregistered slice may have one.

`lib/lean/compiler-digest.verified` (or its fallback file), UTF-8, `\n` line ends, a final newline:

    lean-compiler-digest-verified 1
    <dev>\t<ino>\t<size>\t<mtime>\t<ctime>\tlib/lean/compiler-digest.manifest
    <dev>\t<ino>\t<size>\t<mtime>\t<ctime>\t<path>
    …

with each time as `<seconds>.<9 digits of nanoseconds>`, the manifest's stamp first, then one line per listed file in
the manifest's order. It is machine-local: never shipped, never cached.

## C4. ENTRY.json, the store, and the control generation

An entry is one earlier compile's result, as canonical JSON named by the SHA-256 of its bytes:

```
{"v":1,"module":…,"identity":hex64,"trace":sha256,"contrib":sha256,"reads":sha256|null,"times":sha256|null,
 "commands":sha256|null,"outputs":{"olean":…,"olean.server":…,"olean.private":…,"ilean":…,"ir.sig":…,"ir":…,
 "c":…,"bc":…,"log":…},"toolchain":githash,"compiler":hex64,"reusedCommands":int,"writer":"lake"|"buck",
 "commit":sha|null,"createdAt":RFC3339}
```

`outputs` lists every file the compile makes for the module; an optional part that was not made, such as `.bc` without
LLVM, or the code-generation outputs of a module that postpones code generation (its code-generation job writes them),
is `null`. A restore writes every listed part, and `lake usage audit sample` compares every part its fresh compile
made. `commands` names the blob of per-command replay deltas. `reusedCommands` counts the commands the compile reused;
like `createdAt`, it is metadata that can differ between two compiles of the same inputs.

The store layout `usage/v1/` is the same in the local and the shared backend:

| Path | Content | Writes and reads |
| --- | --- | --- |
| `cas/<sha256>` | immutable blobs: outputs, records, entries | Lake after each successful compile, local or on the build service (local); main's post-merge build (shared). A reader checks the SHA-256 of what it fetched. |
| `idx/<identity>` | JSON array of at most 16 entry names, newest first | written after every blob it names, by the same writers; a lost concurrent update loses a candidate, never soundness |
| `ctl/cutoff` | `{"enabled":bool,"generation":int,"store":<32 hex>,"reason":…,"commit":…,"toolchain":…,"at":RFC3339}` | `decide` reads it (C5 step 1). `store` is the store's identity, 128 random bits, made only when the object is created (create-if-absent: `x-goog-if-generation-match: 0`, or an exclusive link locally) and kept by every later write; a writer that loses the create reads the winner's object and goes on under its identity. A workspace's own local store creates its control on first use; any other store with none (a `--store DIR` a command is handed, a shared store before its auditor's `lake usage control init`) reads as a control with no identity, and a control with no identity keeps nothing (`store-unreadable`); an unreadable one gives `store-unreadable`. Every write (`lake usage control init`, `disable`, `enable`, an audit's disable) is conditional on the object it read (its object generation on the shared store, its bytes under a lock locally) |
| `ctl/audits/<run-id>` | one clean audit's record, below | created once (create-if-absent) by `lake usage audit clean --audit-run`; read by `lake usage control enable --audit-run`; never written by a pull request, the merge queue or ingestion |
| `manifests/<commit>/<builder>.json` | module name to output digests | main's post-merge builds |

Lake's local store is `usage/v1/` in the cache root that every toolchain shares (`Lake.usageStoreCache`):
`$LAKE_CACHE_DIR/usage/v1` when `LAKE_CACHE_DIR` is set and not empty; when it is unset, `$XDG_CACHE_HOME/lake/usage/v1`
or `~/.cache/lake/usage/v1`, never the toolchain's own cache under elan, so that a store survives a toolchain change
that keeps the compiler (its entries are bound by the compiler digest in their identity); and
`<root package>/.lake/cache/usage/v1` when `LAKE_CACHE_DIR` is set but empty or no other directory exists. It does not
depend on `LAKE_ARTIFACT_CACHE`. Each successful compile puts its blobs into `cas/`; the build writes the entries
(each entry's blob, then `idx`) at its end, once it has admitted the toolchain again (C3). The shared store has the
same layout; Lake's cache service (`Lake.CacheService`) serves it, and pull requests and the merge queue only read it.

The control generation. Every keep writes the module's Lake build trace with `usageKeep: {store: S, generation: G}`,
the store identity and generation of the control the build read, and so do the cache mappings and queue lines a keep
publishes. A generation means something only inside one store's control lineage, so Lake's trace reuse, a Lake cache
mapping and a remote cache mapping all take outputs that carry a keep only when the control this build read is
enabled, names the keep's store, and has the keep's generation (`Lake.usageKeepCurrent`); else, and when the build
could not read the control, they are stale and the module goes to `decide`. Outputs a keep restored get no entry in a
build's `-o` outputs file. A compile carries no keep, and a change of generation never invalidates it. Disabling the
cutoff sets `enabled: false` and raises `generation`; enabling it raises `generation` again. So turning the cutoff off
invalidates every keep at once. Buck gets the control as an input bound by digest, so the keys of the decision and
keep-bind actions change with it and no cached decision survives a change.

A clean audit's record, `ctl/audits/<run-id>`, is the JSON object
`{"v":1,"run","attempt","target","disableGeneration","disableAt","commit","toolchain","compiler","staging","stagingCreated","stagingGeneration","manifest":{"sha256","builder"},"kept","compared","notComparable","differ","nondeterministic","verdict","at"}`:
the store it may re-enable (`target`), the disable in force when the audit started (`disableGeneration`, `disableAt`),
the audited run (a cutoff build of `commit` with the cutoff on in a staging store of its own: `staging`, its
`ctl/staging` nonce `stagingCreated`, its control generation, the audited manifest's SHA-256 and builder, and the one
toolchain and compiler its kept entries name), the audit's counts, its verdict (`pass`, `fail`, `unknown`, or `stale`
when the target's control changed during the audit) and its time. An audit writes no record while a mismatch waits
for confirmation, nor when the target's cutoff is on, the staging store has no `ctl/staging` or no enabled control,
or a kept row of the audited manifest does not bind its entry. `lake usage control enable --audit-run ID` re-enables
only when the record's run is `ID`, its target is this store, the control is off at the record's generation and time,
the counts pass (something kept, every kept module compared, none not comparable, nondeterministic or differing; the
verdict alone is not enough), the staging store is neither this store nor its shared store and has a nonce, the
toolchain is not the one the disable names, and the record is later than the disable.

## C5. The decision

The decision code is in `src/lake/Lake/Build/Usage/`, namespace `Lake.Usage`:

- `Closure.ofSetup`: the closure's modules, each with its effective import (C1) and the origin its `importArts` entry
  names, and the import order, computed from the contribs' direct imports only for an ordered question with two or more
  contributors. A module the walk visits with no entry, or with an entry without its origin, gives `binding`; a
  toolchain module whose entry names no record (a toolchain built without records) gives `incomplete-closure`: no
  question about it can be answered, so none holds (C1 R2), where taking it as contributing nothing would let one hold.
  Which parts `importArts` names must agree with the effective import, else `binding`.
- `Answerer.ofClosure` and `Answerer.answer`: the answer to a question from the closure's contribs and the toolchain's,
  memoized per decision.
- `firstChanged`: a trace's first question whose answer differs, with the old and new answers.
- `decidePure`: the verdict over the candidate entries, given the answers and the `io` checks.
- `decide`: the steps below, returning the verdict and the decision record.

`decide` runs these steps in order; a failure at any step is a `compile` with that step's rule:

| Step | Check | Rule on failure |
| --- | --- | --- |
| 1 | `ctl/cutoff` says enabled, and names a store identity | `cutoff-disabled`, with the file's reason; `store-unreadable` for a control with no identity |
| 2 | the module is not `precompile` | `ineligible` |
| 3 | before any keep, for every closure module: its `.qcontrib` names the module and its own SHA-256 equals its digest in COMPILE.json's `contrib_digests` (C3: a workspace module's as its producer recorded it, a toolchain module's as the manifest lists it); a `workspace` module's output binding equals the digests of every part of it that `importArts` names (`olean`, `olean.server`, `olean.private`, `ir.sig`, `ir`; Lake hashes them, Buck has them bound by digest); a `toolchain` module's entry names every part and its record at that module's own path relative to the toolchain's `lib/lean`, each resolving, with its symbolic links, inside the admitted root, and the admission's manifest lists the record with its SHA-256 and each part, with the record's output binding equal to its lines; no toolchain part is hashed per decision: the bytes at those paths are the manifest's exact SHA-256 by the admission the decision takes ("Admission for decisions": one bound manifest, every caller admits first) and by C2's write discipline, which covers the toolchain installation and its files' resolved targets (PC14 r9's build-start snapshot and durable admission record are the defense in depth against a swap); a module is checked as its origin says, never by whether `importArts` names it | `binding` |
| 4 | no `compiled` closure module has `sealedRead` or `complete = false`; no `reconstructed` closure module has `complete = false` (its items are rebuilt from bytes that `compilerDigest` or the manifest's exact projection binds, so its absent seal names keep nothing); and no closure module imports with `all` a module whose contrib has `sealedInternals` | `sealed-closure`, `incomplete-closure`, `seal-breach` |
| 5 | the identity's entries are looked up (local store, then shared); each entry's trace decodes (version, count, table digest), names the entry's identity, carries its `runtimeDigest` and has `searchFree` (C2), never taken from the current setup or COMPILE.json | `binding`, `store-unreadable` or `version` |
| 6 | `decidePure`: the newest candidate with no flag whose questions all hold and whose `io` checks hold gives `keep` | the newest candidate's first failure: `uncacheable`, `question` or `io`; with no candidate, `no-entry` |

Two more rules come from outside these steps: `toolchain-unverified`, from the build's toolchain admission (C3), and
`version`, for a record of another format version at any step. No rule infers anything from a row missing in a trace:
every answer comes from the current closure's records.

`inductive Verdict | keep (entry : EntryName) | compile (reason : Reason)`. A `Reason` holds the rule, the question,
the old and new answers, the module that gives the new answer, and a sentence for people, for example
`resolve Demo.helper: absent → N (def)`.

DECISION.json, version 1, is one JSON line per decision, and one per self-check that found a difference. Every key is
present, `null` where it does not apply. One parser reads it, `Lake.Usage.DecisionRecord.fromJson?`, which refuses a
rule outside the set below and any other combination of `record`, `verdict`, `rule` and `flag`:

| Field | Value |
| --- | --- |
| `v` | `1` |
| `record` | `decision`, or `selfCheck` for a self-check's difference (a diagnostic, never a decision) |
| `module` | the module name |
| `identity` | the compile identity, 64 hex digits |
| `verdict` | `keep` or `compile` for a decision; `null` for a `selfCheck` record |
| `rule` | a compile's rule, one of `cutoff-disabled`, `ineligible`, `binding`, `sealed-closure`, `incomplete-closure`, `seal-breach`, `store-unreadable`, `version`, `no-entry`, `uncacheable`, `question`, `io`, `toolchain-unverified`; `null` for a keep; `selfCheckMiss` for a `selfCheck` record |
| `flag` | the trace flag of rule `uncacheable` (`heartbeats`, `recorderHeap`, `incrLoaded`, `serverImports`, `sealed`, `treeIncomplete`, `io`, `runtime`); `null` with any other rule. People read the pair as `uncacheable:<flag>` |
| `question` | the question whose answer changed |
| `old` | its recorded answer |
| `new` | its current answer |
| `provider` | the closure module that gives the new answer |
| `entry` | the kept entry's name |
| `candidates` | the number of entry names the identity's index gave, at most 16, those that failed to read included |
| `questions` | the question count of the kept entry's trace; for a compile, of the trace whose failure the reason reports; 0 when no trace was read |
| `answerNs` | monotonic-clock nanoseconds the decision spent computing answers |
| `generation` | the control generation the decision read |
| `compile` | of a keep, the compile binding the keep was decided on (`compileBinding`): the SHA-256 of canonical JSON of the compile identity, the toolchain's githash, and for each closure module (by name) its origin, the parts the compile was handed (names) and its contribution digest; no file path, so the build and the audit bind the same compile wherever they find its files. `lake usage audit sample` recompiles from it; `null` for any other record |

With `LAKE_USAGE_DECISIONS=<file>`, `lake build` appends each decision's DECISION.json line to that file. A module
whose Lake build trace is up to date makes no decision and writes no line.

The self-check. After each compile, Lake answers the fresh trace's questions from the contribution records, as a later
decision would, and compares those answers with the ones the compile recorded from its environment. A difference never
causes a keep, and Lake writes it as a `selfCheck` record with the rule `selfCheckMiss`, its first differing question,
the recorded (`old`) and the computed (`new`) answer. The self-check compares the two digests exactly: both
evaluations giving the unvouched marker agree (the decision never keeps on that answer).

| Command | Does |
| --- | --- |
| `lake build -v` | prints `Kept <M> (<N> questions hold)` for a keep and `Compiling <M>: <reason>` for a compile |
| `lake explain MODULE [--json]` | builds MODULE's imports as `lake build` would, describes its compile (COMPILE.json), decides whatever its Lake trace says, and prints the verdict line or, with `--json`, the DECISION.json line; writes nothing of the module; exit 0 either way |
| `lake decide --compile COMPILE.json [--entry ENTRY.json]... [--graph-record RECORD] [--part-digests FILE] [--store URL\|DIR] --out DECISION.json` | the Buck gate's call: admits the compile's toolchain, then decides against the store `--store` names (a `usage/v1` directory alone, or a shared store read through the local one; by default the local store of the workspace in the current directory) with the given entries as candidates (each put into `cas/` first) or, without `--entry`, the store's index; writes the DECISION.json line. `--graph-record`: the module's OneGraph record (C6); one of another `version` gives `version`, one whose `name`, `components`, `is_module`, `prelude`, `precompile`, `imports` or `source` do not bind COMPILE.json and the source bytes gives `binding`, after the rules before step 3. `--part-digests FILE`: a JSON object from each part path `importArts` names to `<sha256 hex>` or `<sha256 hex>:<size>`, which step 3 takes instead of hashing that part |
| `lake usage dump FILE` | prints a `.qtrace`, a `.qcontrib` or an entry for people |
| `lake usage identity --compile COMPILE.json` | prints the compile identity |
| `lake usage audit sample --decisions FILE [--n N] [--seed S] [--json] [--report FILE]` | audits the keeps of the build whose `LAKE_USAGE_DECISIONS` file is `FILE` (required; without it `UNKNOWN`, exit 2), in the order the seed gives, until it compared N of them (every kept module when fewer): a stale or not comparable module is reported and the next in that order takes its place, and a sample that compares fewer than that full count is `UNKNOWN`. It runs as a step after that build and never makes a `lake build` wait: it takes no lock (checks that build nothing, `Workspace.tryNoBuild`, gather the modules' compiles: the first full count in one, any other module in one of its own), each compile runs from staged copies of its inputs under `.lake/audit` with `LEAN_PATH` naming only the toolchain, and when a `lake build` of the workspace starts (its flock of `.lake/build.lock`, read from `/proc/locks`), before a gather or during a compile, it stops and reports `interrupted`. The modules whose last record in `FILE` keeps are sampled, sorted by name, whatever their traces say now, each keep's DECISION.json record read from `FILE`; N is by default max(32, ⌈2% of them⌉) (all when fewer) and S the first 15 hex digits of the SHA-256 of `FILE`. Each module is bound to the build that kept it: its compile binding, computed again, must be the one its record's `compile` names, and each input is staged by reading it once, checking it and writing those bytes: the source against `source`, each workspace import's `.qcontrib` against `contrib_digests`, each import part against that record's output binding, each library and plugin the compile loads against `dynlibs` and `plugins` (one of the toolchain is checked in place), and each object the kept compile observed that its identity does not hold against the kept entry's file checks (`reads`, `ReadCheck.checkRead`: one read per path, every check on it; staged at its place in a copy of the workspace, in whose copy of the package directory the compile runs: a file's bytes, a directory's listing, an absence; a toolchain file is checked and read from the admitted toolchain; any other observation cannot be staged); else the module is `stale` (an input changed or is gone, cannot be staged, or the module cannot be gathered without building), neither a difference nor a pass. A module whose kept entry ran under another runtime than the local one, or whose compile cannot start or is killed by a signal, is not comparable. Each part, and the contribution record, is compared both ways with the kept entry's blobs, never with the files at the module's output paths; a compile that exits with an error is a result that differs. A difference is compiled twice more from clean from the same copies: two that agree with each other (two failures agree) and differ from the entry confirm it and disable the local `ctl/cutoff`; otherwise the module is nondeterministic. Lines `audit: <M>: same \| confirmed: <parts> \| nondeterministic: <parts> \| not comparable: <why> \| stale: <why> \| interrupted: <why>` (a failed compile's difference is the part `exit`), then `usage audit: <N> kept modules recompiled, <D> differ, <S> stale`, or short of the full count `usage audit: UNKNOWN: compared <N> of <T> kept modules (<S> stale, <X> not comparable, <D> differ)`, or `usage audit: UNKNOWN: <why>`; a JSON line `{"module","verdict","detail","keep","parts":{part:{"kept","fresh":[…]}},"seed","control"}` per confirmed or nondeterministic module and a summary `{"audit":"sample","verdict","seed","kept","target","sampled","same","recompiled","differ","stale","confirmed","nondeterministic","notComparable","interrupted","control","outsideLibs","yieldsTo"}`, on stdout and appended to `--report`; exit 0 pass, 1 confirmed, 2 `UNKNOWN` (no kept module, fewer than the full count compared, or the audit failed: no failure exits 1), 3 interrupted, 5 confirmed but not disabled, 6 nondeterministic. The test seam `LAKE_TEST_HOLD_STAGE=<dir>` holds the audit of a module whose `<dir>/<M>.<point>.hold` exists at `gather` (before its compile is gathered), `stage` (its imports staged, its observed files, source and libraries not) or `compile` (all staged), until the hold file is gone |
| `lake usage audit clean --commit SHA --manifest M... [--clean-manifest FILE [--confirm-manifest A --confirm-manifest B]] [--audit-run ID --target URL\|DIR --staging URL\|DIR [--attempt N]] [--toolchain HASH] [--json] [--store URL\|DIR]` | compares every module a cutoff build of `SHA` kept (each `M`: a manifest file or a shared store's manifest URL; with `--audit-run`, a builder whose manifest the staging store holds) with a clean compile of the same identity: in Lake mode a clean `lake build` of the workspace, which must be at `SHA` with no build directory, whose entries give each compile's parts, and two fresh compiles (`Module.recompileInto`) for a mismatch, comparing every part but the log and the contribution record; in manifest mode `--clean-manifest` and the two `--confirm-manifest`s (all of `SHA`), comparing every part but the log. Only parts a fresh compile made are confirmed. A mismatch both fresh compiles agree on disables the cutoff (keeping the store identity read at the start, whatever the generation), with the toolchain of its entry, else `--toolchain`, else this Lake's. Lines: `usage audit: differs: <M>: <parts> (confirmed)`, `nondeterministic: <M>: <parts>`, `not comparable: <M>: <why>`, `needs confirmation: <M>`, then `usage audit: <N> kept modules recompiled, <D> differ` or `usage audit: UNKNOWN: …`; with `--json`, `{"kept","compared","notComparable","differ","nondeterministic","confirm":[M…],"modules":[{"module","source","outcome","detail"}]}`. Exit 0 nothing confirmed, 1 confirmed and the cutoff is off now, 2 nothing compared, 3 mismatches wait for confirmation, 4 a record of the run is there already, 5 confirmed but the disable was not written, 6 `--audit-run` wrote no record where the exit would be 0 |
| `lake usage audit ingest --evidence FILE --commit SHA --run RUN --attempt N --toolchain HASH [--json] [--store URL\|DIR]` | reads the merge-queue sample's evidence `{"v":1,"run","attempt","commit","toolchain","generation","modules":{M:{"identity":<64 hex>,"entry":<entry name>,"fresh":[{part:<64 hex>\|null},{part:<64 hex>\|null}]}}}`; refuses it whole (exit 4) unless run, attempt, commit and toolchain are the flags' and its generation is the store's control's now; reads each entry from the store (in the identity's index, of that module and toolchain, else not comparable); compares only the parts a fresh compile made (a part `null` or left out is not compared); a mismatch both fresh compiles agree on disables the cutoff, conditionally on the control's identity and generation. Lines, `--json` and exits as `audit clean` (1, 2, 5) |
| `lake usage control show [--json] [--store URL\|DIR]` | prints `ctl/cutoff` (`--json`: the object; a store with none: enabled at generation 0 with no `store`, and nothing is created); exit 2 with `usage control: UNKNOWN: …` when it cannot be read |
| `lake usage control init [--store-id ID] [--json] [--store URL\|DIR]` | creates `ctl/cutoff` if absent: enabled, generation 0, a fresh store identity; one that is there stays |
| `lake usage control disable --reason R [--commit SHA] [--toolchain HASH] [--generation G] [--store-id ID] [--json] [--store URL\|DIR]` | turns the cutoff off one generation later (only at generation `G` when given), with the toolchain of the wrong keep (by default this Lake's) |
| `lake usage control enable --audit-run ID [--json] [--store URL\|DIR]` | re-enables on the record `ctl/audits/ID` (its checks above) |

The control commands exit 0 when the control is as asked (also when nothing needed writing), 2 when it cannot be read,
3 when it moved and nothing was written, and 4 when the request was refused: a `--store-id` that is not the stored
identity, or an `enable` whose record is missing or fails a check, naming the record and the field.

`tests/lake/examples/usageDemo` shows these lines on a three-module package: `./demo.sh 1` to `./demo.sh 8` make
scripted edits, and `tests/lake/tests/usageDemo` runs the same steps as a test.

## C6. What the Buck gate reads from OneGraph's artifact

OneGraph's artifact is the import graph that the Buck build writes, `lean-graph.jsonl`: a header, then one JSON line
per module. Buck passes `lake decide` only the module's own record, the `[graph_modules]` file (byte for byte the
module's line of `lean-graph.jsonl`), bound by digest, plus `toolchain_githash` and `toolchain_digest` from the
graph's header in COMPILE.json. `lake decide` uses the record's `version` (it refuses any other), `name` and
`components`, `source` (checked against the source bytes it is given: else `binding`), `is_module`, `prelude`,
`precompile` and `imports` (verbatim into the identity). It uses no other module's record and no closure from the
graph. Lake builds take the same fields from Lake's own module graph, the one that computes `importArts`.

## C7. The soundness gate

| Check | What it checks | Where it runs |
| --- | --- | --- |
| G1, planted faults per question kind | one pair per case: a change that a recorded question sees must compile, and an unrelated twin must keep; every keep's `.olean`, `.ilean`, `.ir`, C file and messages equal a clean build's | `tests/lake/tests/usageFaults` |
| G2, the replay control | replayed decisions on corpora captured from CI runs (the run's base and head builds) give 0 keeps among the known-changed modules (unchanged source, fresh head outputs that differ from base); in the same run a keep-all control flags every known-changed module, and each planted kind flags at least one or prints `UNKNOWN: no detection power for KIND in this corpus`; a known-changed module whose two fresh head compiles differ is listed as nondeterministic, never counted as a pass | replays of the captured corpora |
| G3, the sampled recompile | chosen kept modules recompiled from clean have every artifact equal | `lake usage audit sample`; step 6 of `tests/lake/tests/usageDemo` |
| G4, a check broken on purpose | a mutant commit that disables one rule, never merged, makes the tests fail when run with `EXPECT=fail` | the suites above, on a mutant commit on top of the change under test |
| G5, determinism | two compiles of the same inputs write byte-identical `.qtrace` and `.qcontrib` | `tests/lake/tests/usageTraceDeterminism` (the demo built twice, with `LEAN_NUM_THREADS=1` and `8`); two fresh head compiles in each capture |
| G6, self-check misses | 0 `selfCheckMiss` records | the captured corpora |

## Format versions

`.qtrace` 2, `.qcontrib` 1, COMPILE.json 2, ENTRY 1, DECISION 1, store layout `usage/v1`. A reader refuses any other
version, and the decision then compiles the module with the rule `version`: a trace written before `searchFree` was
(version 1) is refused so. Lake's cache mapping names the trace stored with the outputs (`qts`, its SHA-256), and a
mapping that names none is not restored. The trace itself travels with the outputs, as the cache artifact `qt` and in
the module's archive, so that a restore into a usage store that never held it (another machine, another Lake cache)
takes it, and only if it has the SHA-256 that `qts` names. The other formats the decision reads:

| Format | Version | Reader that refuses another |
| --- | --- | --- |
| `compiler-digest.manifest` | 1 (first line) | `Lean.Toolchain.Manifest.parse`, `compiler-digest.py` |
| `compiler-digest.verified` | 1 (first line) | `Lean.Toolchain.admit` |
| read record (`lean --reads`) | 9 | `Lake.ModuleReads.classify` (`Lean.ReadRecord.version`) |
| module read record (`reads.json`) | 3 | `Lake.ModuleReads.fromJson?` (`moduleReadsVersion`) |
| read checks of an entry | 1 (`"v"`) | `Lake.ReadCheck.fromJsonSet?` (`readChecksVersion`) |
