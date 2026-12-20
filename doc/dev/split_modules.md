# Split modules in this fork

A module `M` can have a public file `M.lean` and a private file `M.private.lean`.
The public file determines the exported `.olean`. A `def` or `theorem` can omit
its value there; the private file must supply it. Plain module importers can
start from the public file without waiting for those values. Code generation
uses the private file through `leanir`.

The declared public types must match unsplit elaboration, including the names
and order of their universe parameters. A theorem header, or a definition with
a proposition-valued type, names inferred universes before section variables
are abstracted, as an ordinary theorem header does. Ordinary axioms and
non-proposition-valued definitions retain their own generalization paths.

## Compiler-generated auxiliary names

A deferred partial definition's `_unsafe_rec` auxiliary is not visible to plain
module importers by name. For example, the public file can declare `steps`, but
it does not expose `steps._unsafe_rec`: that auxiliary can only be generated
once the body exists. Call the declared name `steps`; its compiled
implementation is available through the module's IR, and ordinary native
linking and execution remain supported.

The split/unsplit public-type comparison states this limit explicitly. It
excludes a name only when `Compiler.isUnsafeRecName?` recognises the exact
`_unsafe_rec` suffix and its owner is recorded as a deferred declaration of
that module. It prints each excluded name and the reason. An unsafe-rec
auxiliary of a non-deferred owner is still compared. The C, LCNF and IR
comparisons are not relaxed by this exclusion.

The native `partialClient` fixture imports `SplitMod.Partial` with an ordinary
module import, calls `steps 6`, links, and must print exactly `8`. A planted
type change to a non-deferred owner's unsafe-rec auxiliary must also be
rejected by the public-type comparison.

A proof-only splitter that moves theorem proofs, not partial definitions, does
not encounter this auxiliary-name limit in the declarations it moves.
