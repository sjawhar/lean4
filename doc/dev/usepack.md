# `.usepack`: a module's usage-cutoff records, format 3

With `LAKE_USAGE_CUTOFF` on, each module has one file `X.usepack` beside its `X.olean` (`Lake.UsagePack`,
`src/lake/Lake/Build/UsagePack.lean`). It keeps the module's four records: the usage key (`.usekey`, which Lake writes,
`doc/dev/usekey.md`), the key's importer views (`.usekeyviews`), and the `.usage` and the `.resolved` (which Lean writes
with `--usage`). Format 2 can name a `.usage` or `.resolved` by the build service's digest instead of holding its bytes,
so that a build that takes the module's outputs from the service does not download a record that no decision reads.
Format 3 adds the views record, which a pack can hold or name the same way: version 28 of the key keeps only the views'
heads. Format 1 held every record it named; format 2 had no views record (version 27's key held the views).

Baseline: `fork/v4.36-cachehit-perf` at 6de27841c94d, which writes format 1.

## Bytes

```
P = H 0x0A K W U V
```

`H`, the header, is one line of ASCII with five fields separated by one space each, with no other space:

```
lake-usepack 3 k=<entry> w=<entry> u=<entry> v=<entry>
```

`k`, `w`, `u` and `v` name the `.usekey`, the `.usekeyviews`, the `.usage` and the `.resolved`, in this order. An entry
is one of:

| Entry | Meaning | Bytes in the pack |
|---|---|---|
| `<size>:<digest>` | The pack holds the record. `<size>` is its length in bytes, in decimal without leading `+`. `<digest>` is 32 lowercase hex digits: `Lean.ModuleUsage.Digest.ofBytes` of the record, which is the first 128 bits of its SHA-256. | `<size>` bytes |
| `<size>@<sha256>` | `w`, `u` and `v` only. The pack does not hold the record. The record is the build service's blob whose SHA-256 is the 64 lowercase hex digits `<sha256>` and whose length is `<size>` (`Lake.RemoteExec.Digest`, wire form `<sha256>/<size>`). Its `Digest.ofBytes` is the first 32 of those hex digits. | none |
| `-` | The module has no such record. | none |

`K`, `W`, `U` and `V` are the bytes of the records that the pack holds, in the order `k`, `w`, `u`, `v`, each present
only if its entry is `<size>:<digest>`. So `size P = size H + 1 + the sizes of the held records`.

A `.usekey` is always held, so that an importer, which reads only its imports' keys, reads only the start of each pack.
No header is longer than 512 bytes with its newline (three entries named by the service's digest take 231 bytes).

## Readers

A reader refuses the whole pack, for every record, and takes the module to have no records, when any of these holds:
the header is not one line of this form within the first 512 bytes; the version is not `3`; an entry has another form
(for example `k=<size>@<sha256>`, or upper-case hex); `size P` is not the size the header gives; a held record's
`Digest.ofBytes` is not its `<digest>`; or the pack is larger than 256 MiB. Lake then warns once per read
(`<pack>: not a usage-cutoff pack this Lake can read (...)`), never skips the module on its records, and its importers
take it to have no usage key. A format-1 or format-2 pack is refused this way, and the module compiles.

A record named by `<size>@<sha256>` is fetched by that digest when a reader needs its bytes. Lake asks the build service
in use (`materialize` of contract C5.1, into a temporary file of `$TMPDIR` that Lake then removes) and takes the bytes
only if their size is `<size>` and their SHA-256 is `<sha256>`, the check of every output Lake fetches from the service
(`materializeChecked`); no producer runs again for a blob the service lost. The client writes a
blob at any absolute path it is given: theorem-labs/agent-infra e27dcda,
`build-service/build-remote/internal/daemon/session.go:1003-1034` (`Session.Materialize`, no check of the path) and
`:116-156` (`fetch`: creates the path's directory, writes `<path>.build-remote-<pid>-<n>.tmp` beside it, renames it
into place). When no service is in use, the
service does not answer, it does not have the blob, or the bytes differ, the record is absent: the module compiles, and
the build goes on. A reader that compares a digest before it reads (the `.usage` that a key names, the `.resolved` that a
`.usage` names) compares the first 32 hex digits of `<sha256>` and fetches nothing when they differ.

## Which records Lake writes as digests

Lake writes a pack after each compile:

- A local compile holds every record.
- When Lake takes a compile's outputs from the build service (the module's action ran there or its result was in the
  service's action cache), it does not download the `.resolved`, and writes it as `<size>@<sha256>` of the service's
  record of the action. It does the same for the `.usage` when the outputs hold the compile's part of the usage key
  (`usekey.part`, `doc/dev/usekey-part.md`), and for the views (`usekey.views`) too unless the module had outputs from
  before in that tree: the key needs neither, and an importer's key reads only the key's heads. A module rebuilt over
  its earlier outputs has importers about to be decided, which read its views: they come with its outputs, so that the
  decisions read them without the service. Lake fetches them on their own after the outputs, and when that fetch fails
  the pack names them as `<size>@<sha256>` all the same.

The digests in the pack are the ones of the service record in the module's trace and Lake cache entry
(`remote.outputs.usage`, `remote.outputs.resolved`, `remote.outputs["usekey.views"]`).

Only decisions about the module itself read its `.usage` and `.resolved`: its own usage-cutoff check after an import
changed, and the usage index's pre-filter and check of an earlier compile of it. Only decisions read its views: a
decision about one of its importers, and the usage index's pre-filter. A build that takes every module from the service
and decides about none fetches no record.

## Copying packs

A pack is valid wherever it is copied, as format 1 was, but a record it names by a digest can be read only where that
build service is reachable. A tool that moves packs to a machine without the service, or that must read the records
there, either fetches each named blob and writes the pack again with the record held (`<size>:<digest>`, the bytes
appended in order), or treats the module as having no records.
