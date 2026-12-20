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

## Unknown axiom dependencies

A module stores an axiom entry only when it knows the complete dependencies.
If an entry is absent, readers walk a loaded body or report an exported
theorem or definition stand-in as unresolved, not as a real axiom. This also
applies to an unsplit module's private theorem when its proof uses an unloaded
deferred declaration from an import. The original declaration kind is retained
for private stand-ins exported under `backward.privateInPublic`.

`Lean.collectAxioms` rejects unresolved dependencies by default.
`onUnresolved := .ignore` returns only the known axioms, while
`Lean.collectAxiomsCore` reports the known axioms and unresolved names
separately. `#print axioms` reports that the result is unknown instead of
printing a partial list as if it were complete.


## Compiler-generated auxiliary names

A deferred partial definition's `_unsafe_rec` auxiliary is not visible to plain
module importers by name. For example, the public file can declare `steps`, but
it does not expose `steps._unsafe_rec`: that auxiliary can only be generated
once the body exists. Call the declared name `steps`; its compiled
implementation is available through the module's IR, and ordinary native
linking and execution remain supported.

The split/unsplit public-type comparison states this limit explicitly. It
excludes a name only when `Compiler.isUnsafeRecName?` recognises the exact
`_unsafe_rec` suffix, the owner is a deferred declaration whose original kind is
`.opaque` (a deferred `partial def`), the auxiliary is absent from the split
exported file, and the unsplit file exports it. It prints each excluded name
and the reason. If the split file exports the auxiliary, the comparison checks
it normally. An unsafe-rec auxiliary of a non-deferred owner is also compared.
The C, LCNF and IR comparisons are not relaxed by this exclusion.

The native `partialClient` fixture imports `SplitMod.Partial` with an ordinary
module import, calls `steps 6`, links, and must print exactly `8`. Planted type
changes must be rejected for a non-deferred owner's auxiliary and for a present
`steps._unsafe_rec` auxiliary.

A proof-only splitter that moves theorem proofs, not partial definitions, does
not encounter this auxiliary-name limit in the declarations it moves.
