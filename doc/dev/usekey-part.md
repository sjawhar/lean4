# `usekey.part`: the compile's part of a module's usage key

`lean --usage=U --usekey=P` writes `P`, the part of the module's usage key (`.usekey`) that is a function of the
compile's own inputs and outputs (`Lean.ModuleUsage.writeUsekeyPart`). Lake joins it with the fields only Lake has
(`local`, `input`, `closure`) into the `.usekey`, whose format (`usekeyVersion` 24) and bytes do not change. A
service action declares `P` as an output, so an all-cached build fetches it instead of computing the key. With
`--usage-compact=K`, Lean also writes `K`, the compact record of the `.usage` that the usage index keeps; an all-cached
build fetches `K` only for the index, apart from `P`.

This is format version 2. Version 1 held the compact record as a third segment of `P`, with a header field `compact`
for its size.

Baseline for "today": `fork/v4.36-cachehit-perf` at 6de27841c94d, `src/lake/Lake/Build/UsageCutoff.lean`
(`Module.writeUsekey`, `UsageSidecar.importerJson`, `modsysHash`, `PrefilterUsage`).

## Invocation

- `--usekey=FILE` (long option only). Without both `-o` and `--usage`, `lean` prints an error and exits with code 1
  before it elaborates.
- `--usage-compact=FILE` (long option only). Without `--usekey`, `lean` prints an error and exits with code 1 before it
  elaborates.
- Lean writes the compact record first, then `P`, after the `.usage` (`P` is the last output), each once, by replacing
  it (`writeFileReplacing`).
- What it reads: `importArts` of the `--setup` file (empty without one), the `.olean` it wrote at `-o`, and the data it
  wrote to the `.usage`. It reads no other module's `.usage`, `.usekey` or pack.
- Service action: `--usekey=usekey.part --usage-compact=usage.compact` come right after `--usage=<lib>/M.usage` in
  argv, and `usekey.part` and `usage.compact` are declared outputs (fixed names in the input root, as `reads.json`). A
  local compile: `--usekey=<lib>/M.usekey.part --usage-compact=<lib>/M.usage.compact`, as Lake chooses.

## Bytes

```
P = H 0x0A I
```

- `H`, the header: one JSON object, UTF-8, printed as `Json.compress` prints it (keys in byte order, no whitespace).
  It holds no byte `0x0A`.
- `I`, the importer segment: `header.importer` bytes.
- `size P = size H + 1 + header.importer`. A reader refuses `P` (writes no key) if the size differs, `H` does not
  parse, a field is missing or has another JSON type, or `version` is not `2`.

Value forms:
- digest: a string of 32 lowercase hex digits (`toJson Lean.ModuleUsage.Digest`).
- name: `Lean.ModuleUsage.nameToJson`, a JSON array of the components root first, a string component printed as
  `Json.renderString` prints it, a number component in decimal.

## Header

The keys, in this order:

| Key | JSON type | Value |
|---|---|---|
| `extra` | array of `[name, digest \| null, digest \| null]` | One element per entry of the `.usage`'s `extra` list, in its order, with duplicates (the list can name a module more than once). For module `m`: the XXH3-128 (`Lean.ModuleUsage.fileDigest`) of the file `(importArts.find? m).bind (·.olean?)`, or `null` when there is none; then `m`'s entry of the `.usage`'s `importedDigests`, or `null` when it has none. |
| `importedClosures` | array of `[name, digest]` | The `.usage`'s `importedClosures`, as it has them (sorted by `Name.quickLt`, each name once). |
| `importer` | number | `size I`. |
| `modsys` | digest | `modsysHash` of `importArts` as today: `Enc` from `{}`; for each `(m, arts)` of `importArts` in its order (`NameMap`, `Name.quickCmp`) with `arts.oleanServer?.isSome`, `.name m`, `.nat arts.toArrays.flatten.size`, then `.digest (fileDigest p)` for each `p` of `arts.toArrays.flatten` in order; then `finish`. |
| `olean` | digest | `fileDigest` of the `-o` file, read once after Lean wrote it. |
| `oleanSha` | digest | `Lean.ModuleUsage.Digest.ofBytes` (the first 128 bits of SHA-256) of the same bytes. A client compares its hex with the first 32 hex digits of the SHA-256 that a service's record gives for the `.olean`, and `usage` likewise with the record's `.usage`, so that a part from a run whose record names other bytes gets no key. |
| `refused` | `null` or string | `"uncovered"` when a module of `importArts` is not among the `.usage`'s `digested` names: Lake writes no key ("a workspace module of its closure had no digests when it compiled"). When it is not `null`, `importer` is `0`, the compact record is empty, and the other fields still hold their values. |
| `usage` | digest | `Lean.ModuleUsage.Digest.ofBytes` of the `.usage` bytes Lean wrote. |
| `version` | number | `2`, this format. |

## Segment `I`: the importer view

The bytes `(UsageSidecar.importerJson u).compress` gives today for the `.usage` `u` that Lean wrote: a JSON object
with these keys in this order: `closure`, `extDecls`, `extInsts`, `extMods`, `extScopes`, `headerDigest`,
`importedClosures`, `indirect`, `moduleDigest`, `own`, `ownTheorems`, `provides`, `providesDigest`, `sealedReads`,
`sealedReadsComplete`, `specKeys`. Each value is printed as the `.usage` prints the field of the same name, except
that `own` and `importedClosures` follow `NameMap` order: sorted by `Name.quickCmp`, each name once, with the value
of the name's last entry in the `.usage`. (The `.usage` already writes both sorted, and `own` has no repeated name;
the rule fixes the bytes if it ever has one.) Lake puts `I` unchanged as the value of the key's `importer`.

## The compact record (`--usage-compact`)

`Lean.ModuleUsage.PrefilterUsage.encode p header.usage` with `p` the `.usage`'s `noskip`, the names of its
`digested` entries in order, its `used`, the names of its `extra` entries in order (duplicates kept) and its
`specLookups`: the bytes Lake's `compactUsageToWrite?` writes today, and the bytes version 1 held as its segment `C`.
The file is empty when `encode` gives `none` (a number component of 2^64 or more) or `refused` is not `null`, and it is
written either way, since a service action's declared outputs must exist.

## The joined key (Lake)

Lake writes the `.usekey` as

```
{"closure":C,"extra":E,"importer":I,"input":"<hex>","local":"<hex>","modsys":M,"olean":O,"usage":U,"version":24}
```

`C` is `toJson` of the `closureHash` today's writer computes: it folds the direct imports' current keys, and each one
must equal the header's `importedClosures` entry for that module. `E` is the compressed JSON array of
`[name, olean, moduleDigest]` for each header `extra` entry whose module `findModule?` finds. An entry with a `null`
refuses the key. Its digest must equal the binding's `moduleDigest`, and its `olean` must equal `contentHash` of the
local `.olean` that `importArts` names, so that `E` is today's `extra`. `M`, `O` and `U` are `toJson` of the header
values. `I` is the importer segment. Without `"input":"<hex>",` the same bytes give the usage-index name
(`Hash.ofString`), as today. Lake keeps today's client checks (source stamps, untrusted closure modules before and
after, the `closure` and `extra` bindings, and on a local compile `modsys` against `modsysBefore`).

## Module `Lean.Util.ModuleUsage.Prefilter`

The file is `src/Lean/Util/ModuleUsage/Prefilter.lean`, in namespace `Lean.ModuleUsage`, and everything listed is
public. Its bytes are those of Lake's `PrefilterUsage` at 6de27841c94d (format `LKUP\x02`, and it reads format 1).

```lean
structure PrefilterUsage where
  noskip : Bool
  digested : Array Name
  used : Array (Name × Array (Name × Digest))
  extra : Array Name
  specLookups : Array (Digest × Digest)

namespace PrefilterUsage
def magic : ByteArray
def digestedHash (ns : Array Name) : UInt64
def usedKey (m : Name) (cs : Array (Name × Digest)) : UInt64 × UInt64
def mixDigest (h : UInt64) : Option Digest → UInt64
def digestsSeed : UInt64
def digestsHash (cs : Array (Name × Digest)) : UInt64
structure Header where
  noskip : Bool
  digested : UInt64
  used : Array (UInt64 × UInt64 × UInt64)
def encode (u : PrefilterUsage) (usage : Digest) : Option ByteArray
def isCurrent (bytes : ByteArray) : Bool
def decode? (bytes : ByteArray) : Option (Digest × PrefilterUsage)
def readHeader? (file : System.FilePath) : BaseIO (Option Header)
end PrefilterUsage
```

Lake keeps `UsageSidecar.toPrefilter` and `PrefilterUsage.coversClosure`, which take Lake's types.

## Code ownership

Lean side (`src/Lean/**`, `src/util/shell.cpp` for the option table, tests, this file): `writeUsekeyPart`,
`--usekey`, `--usage-compact`, the Prefilter module. Lake side (`src/lake/**`): `acceptUsekey`, the argv and outputs,
the joining, and the switch of Lake's readers to the Prefilter module.
