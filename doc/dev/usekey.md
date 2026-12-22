# `.usekey`: a module's usage key, version 28

A module's usage key binds its usage records to its outputs: Lake writes it after each compile with `LAKE_USAGE_CUTOFF`
on (`Lake.Module.acceptUsekey`, from the compile's part, `doc/dev/usekey-part.md`), keeps it in the module's pack
(`doc/dev/usepack.md`, record `k`), and every importer of the module reads it. Version 27 held the module's two
importer views, what importers' checks read of its `.usage`: about 35 KB per module of F0's slice (machcsl-riscv
a821da12), 326 MB that every all-cached build of the slice fetched from the build service in the compiles' parts, though
no decision of such a build reads a view (runs/measure-8ea6a2b33e0e.AYu2E8, runs/measure-d8913f2e7e40.RX3H7R).

Version 28 keeps in the key only the digests per view that the key's own checks and every importer's key read (the
view's head), and puts the views in a record of their own, the module's views (`.usekeyviews`, record `w` of the pack),
which the key names by its digest. A decision that reads a view reads that record: from the pack, or, for a module Lake
took from the build service and that had no outputs before in that tree, from the service by its digest, as it reads a
`.usage` that stays with the service. A build that decides about no module reads no views. A module rebuilt over its
earlier outputs has importers about to be decided: its views come with its outputs.

## Bytes

One line of JSON, printed as `Json.compress` prints it (keys in byte order, no whitespace):

```
{"closure":C,"extra":X,"flat":F,"importer":H,["importerE":HE,]["input":"<hex>",]"local":"<hex>","log":G,
 "modsys":M,"olean":O,"pins":P,["private":R,]["server":S,]"usage":U,"version":28,"views":W}
```

Every key but `importer`, `importerE`, `version` and `views` is version 27's (`doc/dev/usekey-part.md`, "The joined
key").

| Key | Value |
|---|---|
| `importer` | The head of the private view: `{"closure":c,"importedClosures":ic,"imports":i,"moduleDigest":m,"table":t}`, the view's `closure`, `importedClosures` (an array of `[name, digest]`, as the view has it), `imports`, `moduleDigest` and `table`. |
| `importerE` | The head of a `module` file's exported view: `{"closure":c,"imports":i,"moduleDigest":m,"table":t}`; absent when the module has no exported view (version 27's `importerE` absent). |
| `version` | `28`. |
| `views` | `{"digest":d,"importer":n,"importerE":nE}`: `d` the `Lean.ModuleUsage.Digest.ofBytes` of the module's views record, `n` the size of its private view, `nE` the size of its exported view or `null`. |

The head fields are the view's own fields of the same name: `closure`, the module's closure digest; `importedClosures`,
each direct import's closure as the compile imported it (the private view only: the usage index's pre-filter and the
module's own check read the key's, `changedDirectImport?`, and `edgesCurrent` an importee's); `imports`, the digest of
its header imports (`Lean.ModuleUsage.importsDigest`); `moduleDigest`, the view's module digest; `table`, the digest of
the view's compiler-table record. The private and exported heads have the same `closure` and `imports`.

## The views record (`.usekeyviews`)

`V = I E`: `I`, the private view, `views.importer` bytes; `E`, the exported view, `views.importerE` bytes when that is
a number. Each view is version 27's view, byte for byte: the bytes
`(ImporterView.importerJson v importedClosures).compress` gives (`doc/dev/usekey-part.md`, "The importer views"). A
service compile writes `V` as the declared output `usekey.views` (`lean --usekey-views`); a local compile writes it
beside the part; Lake's own key path (no part) writes it from the `.usage`.

## Lake's binding of an importee

- The binding (`readImportSidecarsOf?`, `keyView`) reads the key alone, as in version 27, and binds the head of the
  view at the importer's level (`ImportView.of`) to the importee's outputs by `olean` (and `server`, `private` for the
  private view of a `module` file). The checks that read only a head take it there: the key's closure (`closureHash`:
  each direct import's `closure`), the closure rows (`KeyRows.digestCheck?`, `flatClosureMismatch?`: `imports` and
  `table`), each `extra` entry (`moduleDigest`), whether a closure module has a key that binds its records
  (`untrustedClosureModules`), and the imported closures (`changedDirectImport?`, `edgesCurrent`, the pre-filter's
  comparison of a candidate's key).
- A check that reads more of a view (a decision about an importer: `UsageDecide`'s reads of an importee's own and
  provided names, extension digests and sealed reads, the usage index's pre-filter `usagePrefilter`, the spec-cache
  providers) reads the importee's view
  (`importView?`): the views record of the importee's pack, held or fetched by the service digest the pack names
  (`Lake.readSidecarBytes?`), once per build and importee. Lake takes the view only if the record's `Digest.ofBytes` is
  the key's `views.digest`, its size is `views.importer + (views.importerE or 0)`, the view at the importer's level
  parses, and its `closure`, `imports`, `moduleDigest`, `table` (and for the private view `importedClosures`) are the
  head's. Otherwise the importee has no view
  for that decision, with a line in the log that names the reason: the decision takes the importee to have no usage
  key, so the importer compiles, as for an importee without a key.

## What a reader of version 27 must change

- Read `version` 28.
- `importer` and `importerE` hold the heads, four digests each; a reader that read a view from the key reads it from the
  views record: the pack's `w` record (`doc/dev/usepack.md`, format 3), held or named by the service's digest, split at
  `views.importer`, and checks the record against `views.digest` and each view against its head as Lake does.
- The key's bytes are other bytes for the same compile, so its `Hash.ofString` (the usage-index name of a key written
  without `input`) is another name: a usage index written by version 27 finds no entry.
