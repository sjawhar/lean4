# `usekey.part`: the compile's part of a module's usage key, format 6

`lean --usage=U --usekey=P --usage-compact=K` writes `P`, the part of the module's usage key (`.usekey`) that is a
function of the compile's own inputs and outputs (`Lean.ModuleUsage.writeUsekeyPart`), and `K`, the compact record of
the `.usage` that the usage index keeps. Lake joins `P` with the fields only Lake has (`local`, `input`, `log`,
`closure`) into the `.usekey`, whose format (`usekeyVersion` 27, `Lake.Module.writeUsekey`) and bytes do not change, and
makes the same refusals as `writeUsekey` without reading the `.usage`. A service action declares `P` and `K` as outputs,
so an all-cached build fetches them instead of computing the key.

Baseline for "today": `linux-2693/v5-integration` at 1d711ec30ebd, `src/lake/Lake/Build/UsageCutoff.lean`
(`Module.writeUsekey` :2402-2472, `ImporterView.importerJson` :769, `UsageSidecar.pins` :1568, `pinsHash` :1585,
`modsysHash` :1528, `flatClosure` :2360, `UsageSidecar.uncoveredModule?` :2079, `PrefilterUsage`).

Format 3 is format 2 (no compact segment in `P`; the compact record in its own file) carried over to key version 27:
the header gains the closure rows, the pins and their hash, the closure strategy, a `module` file's `.olean.server` and
`.olean.private` hashes, and the exported importer view as a second segment.

Format 4 is format 3 without a digest of any import's artifacts: the header drops `modsys` (the pins' hash) and
`modsysAll` (the hash of the closure's `module` files), and each `extra` entry drops the hash of the module's `.olean`.
The compile's read record (`lean --reads`, `Lean.ReadRecord`) holds every file the compile reads, and with the usage
cutoff on, the key holds an import's usage, not the bytes of its artifacts: a part that read those bytes at the end of
the compile left the module with no key. Lake supplies the three from the hashes it holds of the artifacts it handed
the compile (`contentHash`), the same `fileDigest` bytes.

Format 5 is format 4 without the closure rows and the pins, whose bytes grew with the closure: about 172 bytes per
module of the closure, 309 KB per module of F0's slice (machcsl-riscv a821da12, mean closure 1,894 modules), 2.88 GB
that every all-cached build of the slice fetched from the build service. The header drops `closureFlat` and `pins`,
and gains `rows` (one hex digit of flags per module of `importArts`), `rowsData` and `rowsDataModules` (digests of the
header-imports and compiler-table digests of the rows with data) and `rowsExact`. Lake derives the pins from `rows`,
and checks the rows against its own bindings by the two digests, reading the `.usage`'s `closureFlat` rows, as format
4 did, only when the digests do not show every row to hold (below). Every other header field, the segments, the
compact record and the joined key (version 27, the same bytes for the same compile) are as in format 4.

Format 6 is format 5 without the importer views, which the key of version 28 no longer holds (`doc/dev/usekey.md`):
`P` is the header alone, and the views go to a file of their own, `usekey.views` (`--usekey-views`), which a service
action declares and Lake leaves with the service until a decision reads a view. The header gains each view's head
(`importerHead`, `importerEHead`: the four digests the key keeps) and `views` (the digest of `usekey.views`); `importer`
and `importerE` give the views' sizes in `usekey.views`. Every other field is format 5's.

## Invocation

- `--usekey=FILE` (long option only). Without both `-o` and `--usage`, `lean` prints an error and exits with code 1
  before it elaborates.
- `--usage-compact=FILE` (long option only). Without `--usekey`, `lean` prints an error and exits with code 1 before it
  elaborates.
- `--usekey-views=FILE` (long option only): where `lean` writes the importer views. Without `--usekey`, `lean` prints an
  error and exits with code 1 before it elaborates; with `--usekey` and without it, `lean` writes them to `P.views`
  (`P` the `--usekey` file).
- Lean writes the compact record first, then the views, then `P`, after the `.usage` (`P` is the last output), each
  once, in place.
- What it reads: `importArts` of the `--setup` file (empty without one), by name only, the `.olean` (and for a `module`
  file its `.olean.server` and `.olean.private`) it wrote at `-o`, which the runtime's save recorded as the compile's own
  creates, and the data it wrote to the `.usage`. It reads no import's artifact, and no other module's `.usage`,
  `.usekey` or pack.
- Service action: `--usekey=usekey.part --usage-compact=usage.compact --usekey-views=usekey.views` come right after
  `--usage=<lib>/M.usage` in argv, and the three are declared outputs (fixed names in the input root). A local compile:
  `--usekey=<lib>/M.usekey.part --usage-compact=<lib>/M.usage.compact --usekey-views=<lib>/M.usekey.views`.

## Bytes

```
P = H 0x0A
V = I E
```

- `H`, the header: one JSON object, UTF-8, printed as `Json.compress` prints it (keys in byte order, no whitespace).
  It holds no byte `0x0A`.
- `V`, the file `usekey.views`: `I`, the private importer view, `header.importer` bytes; `E`, the exported importer
  view, `header.importerE` bytes when that is a number, none when it is `null`. `Digest.ofBytes V` is `header.views`.
- `size P = size H + 1` and `size V = header.importer + (header.importerE or 0)`. A reader refuses `P` (writes no key)
  if a size differs, `H` does not parse, a field is missing or has another JSON type, or `version` is not `6`. Lake
  does not read `V` to make the key.

Value forms:
- digest: a string of 32 lowercase hex digits (`toJson Lean.ModuleUsage.Digest`).
- name: `Lean.ModuleUsage.nameToJson`, a JSON array of the components root first, a string component printed as
  `Json.renderString` prints it, a number component in decimal.

## Header

The keys, in this order:

| Key | JSON type | Value |
|---|---|---|
| `extra` | array of `[name, digest \| null]` | One element per entry of the `.usage`'s `extra` list, in its order, with duplicates (the list can name a module more than once): module `m` and `m`'s entry of the `.usage`'s `importedDigests`, or `null` when it has none. |
| `flat` | boolean | `flatClosure` as Lean computes it from its own header and `importArts`: for a `module` file, whether a module of `importArts` is a `module` file (`ImportArtifacts.toArrays.size > 1`); otherwise, whether a direct import is one. |
| `importedClosures` | array of `[name, digest]` | The `.usage`'s `importedClosures`, as it has them (sorted by `Name.quickLt`, each name once). |
| `importer` | number | `size I`. |
| `importerE` | number or `null` | `size E`; `null` when the `.usage` has no `exported` object (not a `module` file, or one without exported digests). |
| `importerEHead` | object or `null` | The head of `E`: `{"closure":c,"imports":i,"moduleDigest":m,"table":t}`, `E`'s fields of those names (digests); `null` when `importerE` is. |
| `importerHead` | object | The head of `I`, in the same form. |
| `olean` | digest | `fileDigest` of the `-o` file, read once after Lean wrote it. |
| `oleanSha` | digest | `Lean.ModuleUsage.Digest.ofBytes` (the first 128 bits of SHA-256) of the same bytes. A client compares its hex with the first 32 hex digits of the SHA-256 that a service's record gives for the `.olean`, and `usage` likewise with the record's `.usage`. |
| `private` | digest or `null` | For a `module` file (the header's `module` keyword), `fileDigest` of `-o` with the extension `.private` added (`FILE.olean.private`); otherwise `null`. |
| `refused` | `null` or string | `"uncovered"` when `uncovered` names a module: Lake writes no key. When it is not `null`, `importer` is `0`, `importerE` is `null` and the compact record is empty; the other fields still hold their values. |
| `rows` | string | One lowercase hex digit per module of `importArts`, in its order (`NameMap` order, as Lake's `importArts`): the sum of `1` when a row of the `.usage`'s `closureFlat` names the module, `2` when that row has data (`hasData`), `4` when it is `importAll`, `8` when it has IR (`hasIR`); for a module with several rows, the last one's. `0` for a module of `importArts` that the compile did not load. Every digit is `0` when `closureFlat` is `[]` (a closure without a `module` file). Size: the size of `importArts`, 1.9 KB at F0's mean closure. |
| `rowsData` | digest | `Enc` from `{}`: `.nat n`, `n` the number of modules whose `rows` digit has `2`; then for each of them, in `importArts` order, `.name m`, the row's `imports` and its `table` each as `.opt` of `.digest` (`.u8 0` for `null`, `.u8 1` then the digest). `Digest.ofBytes` of the bytes (`Enc.finish`). |
| `rowsDataModules` | digest | `rowsData` over only those of them whose artifacts in `importArts` are a `module` file's (`ImportArtifacts.toArrays.size > 1`). |
| `rowsExact` | boolean | Whether each row of `closureFlat` names a module of `importArts` and no module has two rows. When it is `false`, Lake checks the rows of the `.usage` itself (step 6). |
| `server` | digest or `null` | As `private`, for `FILE.olean.server`. |
| `uncovered` | name or `null` | `UsageSidecar.uncoveredModule? importArts flat`: the first module of `importArts`, in its order, that is not among the `.usage`'s `digested` names, considering only the modules the compile loaded with data (closure rows with `hasData`) when `flat` holds and there are rows. Lake's message: "`{uncovered}`, of its closure, had no digests when it compiled". |
| `usage` | digest | `Lean.ModuleUsage.Digest.ofBytes` of the `.usage` bytes Lean wrote. |
| `version` | number | `6`, this format. |
| `views` | digest | `Digest.ofBytes V`. |

## The importer views `I` and `E` (`usekey.views`)

Each segment is the bytes `(ImporterView.importerJson v importedClosures).compress` gives for the `.usage` Lean wrote:
a JSON object with these keys in this order: `closure`, `extDecls`, `extInsts`, `extMods`, `extScopes`, `headerDigest`,
`importedClosures`, `imports`, `indirect`, `moduleDigest`, `own`, `ownTheorems`, `provides`, `providesDigest`,
`sealedReads`, `sealedReadsComplete`, `specKeys`, `table`.

- `I` is `UsageSidecar.privateView` with the `.usage`'s `importedClosures`: each field as the `.usage` prints the field
  of the same name, `table` the digest of its `table` record (its `"digest"`).
- `E` is the `.usage`'s `exported` object as `importerViewOfJson` reads it, with no imported closures
  (`"importedClosures":[]`) and the `.usage`'s top-level `sealedReads` and `sealedReadsComplete`; `table` is the digest
  of the exported `table` record.

In both, `own` and `importedClosures` follow `NameMap` order (sorted by `Name.quickCmp`, each name once, the value of
the name's last entry); the other fields keep the `.usage`'s order. They are version 27's key's `importer` and
`importerE`, byte for byte; version 28 keeps `V` as the module's views record (`doc/dev/usekey.md`).

## The compact record (`--usage-compact`)

`Lean.ModuleUsage.PrefilterUsage.encode p header.usage` with `p` the `.usage`'s `noskip`, the names of its `digested`
entries in order, its `used`, the names of its `extra` entries in order (duplicates kept) and its `specLookups`: the
bytes Lake's `PrefilterUsage.encode` makes of the parsed `.usage` today. Empty when `encode` gives `none` (a number
component of 2^64 or more) or `refused` is not `null`, and written either way.

## Pins from `rows`

Lake's `UsageSidecar.pins` of `importArts` for the rows: with every digit of `rows` `0`, each `module` file of
`importArts`, in its order, pinned whole (`true`); otherwise, in `importArts` order, each `module` file whose digit has
`1`: `true` when the digit does not have `2` (no data), else `false` when it has `8` (IR); a `module` file whose digit
has `2` without `8`, or that has no row, is not pinned. These are the pins format 4's header held: the key's `pins`
value is their JSON, `[[name, boolean], ...]` with each name as `nameToJson` gives it, printed as `Json.compress`
prints it.

## The joined key (Lake)

Version 28 (`doc/dev/usekey.md`):

```
{"closure":C,"extra":X,"flat":F,"importer":H,["importerE":HE,]["input":"<hex>",]"local":"<hex>","log":G,
 "modsys":M,"olean":O,"pins":P,["private":R,]["server":S,]"usage":U,"version":28,"views":W}
```

`H`: the header's `importerHead` with the header's `importedClosures` added (`importedClosures` second, in `NameMap`
order as `I` has them); `HE`: the header's `importerEHead` (`importerE` absent when that is `null`). `W`:
`{"digest":<views>,"importer":<importer>,"importerE":<importerE>}` of the header. The other values are version 27's:

(one line, no whitespace). `C`: Lake's `closureHash`, with the header's `importedClosures` when `flat` is false.
`X`: the compressed JSON array of `[name, olean, moduleDigest]` for each header `extra` entry whose module
`findModule?` finds, with `olean` Lake's `contentHash` of the module's `.olean` in `importArts` and `moduleDigest`
the header's. `F`: `toJson flat`. `G`: Lake's `logDigest` of the compile's log. `M`: Lake's
`pinsHash` of the pins from `rows` over `importArts` (`Enc` from `{}`: `.nat pins.size`; for each pin `(m, whole)`,
`.name m`, `.bool whole`, then `.u8 1`, `.nat paths.size` and `.digest (contentHash p)` for each `p` of `paths`, which
are `arts.toArrays.flatten` when `whole` and `arts.toArrays[1]` (the IR row, or none) otherwise; `.u8 0` for a pinned
module not in `importArts`). `O`, `U`: `toJson` of the header values. `P`: the JSON of the pins from `rows`, the bytes
format 4's header held. `R`, `S`: the header's `private` and `server`, present exactly when Lake's
`presetup.isModule` holds (a `null` there refuses).
Without `"input":"<hex>",` the bytes give the usage-index name (`Hash.ofString`).

## What Lake's `acceptUsekey` reads, in order

1. The source stamps, as `writeUsekey`.
2. `P`: its size and `version` 6, else no key.
3. `flat`: Lake's `flatClosure presetup importArts` must equal the header's.
4. `refused`: with `"uncovered"`, no key, with the message that names `uncovered`.
5. A local compile only: Lake's `modsysHash` of `importArts` now must equal `modsysBefore`, taken as the compile
   started.
6. The closure rows. With `rowsExact` `false`, this whole step reads the `.usage`'s `closureFlat` rows, as format 4
   did (on the build service Lake fetches the `.usage`). With `rowsExact`: the modules loaded with data are those whose
   `rows` digit has `2`, none when every digit is `0`; `untrustedRead? flat untrustedBefore`, then
   `untrustedRead? flat (untrustedClosureModules …)`, each with that set as `loadedWithData?`. Then the row check
   (`flatClosureMismatch?`, `moduleFilesOnly := !flat`): for each module whose digit has `2` (only the `module` files
   with `moduleFilesOnly`), in `importArts` order, its level must be the digit's (`importAll`, `4`, as `ImportView.of`
   of its artifacts needs), it must be findable, and its binding (`importUsage?`) must exist; `Enc` of each binding's
   `imports` and `table`, as `rowsData` encodes the rows', must give `rowsData` (`rowsDataModules` with
   `moduleFilesOnly`). Then the rows hold. When every digit is `0` (no rows), they hold with `moduleFilesOnly` and fail
   otherwise ("its record has no closure rows"), as in format 4. If one of the checks fails, Lake runs format 4's row
   check on the `.usage`'s `closureFlat` rows, which gives the verdict and its reason. So the verdict is always format
   4's.
7. `importedClosures`: `closureHash` (with them when `flat` is false).
8. `extra`: per entry (`findModule?`; the binding's `moduleDigest` must equal the header's, and the `.olean` hash is
   Lake's `contentHash`).
9. Pins: the pins from `rows` (with `rowsExact` `false`, from the `.usage`'s `closureFlat` rows, by the same rule);
   Lake's `pinsHash` over `importArts`.
10. The join, with `pins`, `olean`, `usage`, `server`, `private`, the heads and `views`; `V` goes to the module's pack
    as its views record (`w`), held for a local compile, named by the service's digest of `usekey.views` for a service
    compile (Lake does not download it).
11. A service compile: `oleanSha` and `usage` against the run's record (Lake checks it before step 5).

## Module `Lean.Util.ModuleUsage.Prefilter`

`src/Lean/Util/ModuleUsage/Prefilter.lean`, namespace `Lean.ModuleUsage`, public, bytes as Lake's `PrefilterUsage` at
1d711ec30ebd (format `LKUP\x02`, reads format 1): `structure PrefilterUsage` (`noskip`, `digested`, `used`, `extra`,
`specLookups`), and in `PrefilterUsage`: `magic`, `digestedHash`, `usedKey`, `mixDigest`, `digestsSeed`, `digestsHash`,
`structure Header` (`noskip`, `digested`, `used`), `encode`, `isCurrent`, `decode?`, `readHeader?`. Lake keeps
`UsageSidecar.toPrefilter` and `PrefilterUsage.coversClosure`.

## Code ownership

Lean side (`src/Lean/**`, `src/util/shell.cpp`, tests, this file): `writeUsekeyPart`, `--usekey`, `--usage-compact`, the
Prefilter module. Lake side (`src/lake/**`): `acceptUsekey`, the argv and outputs, the joining, Lake's readers on the
Prefilter module.
