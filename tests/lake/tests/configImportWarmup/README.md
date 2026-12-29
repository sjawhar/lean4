# Configuration import warming

Run from the repository root with a matching installed toolchain:

```sh
LAKE=/absolute/toolchain/bin/lake bash tests/lake/run_test.sh tests/configImportWarmup
```

Requires Bash, Python 3, `cc`, `mkfifo`, `realpath`, `timeout`, Linux `/proc` and libc
interposition through `LD_PRELOAD`. Other platforms print an explicit skip; no read
observation runs there. All generated and modified files stay in ignored `work/`,
replaced on the next run.

Lake reads an artifact whole only when its first block did not come from memory. The
observer supplies the clock value that follows each read, so the cases for a device and
for memory do not depend on the machine.

The real Lake CLI must preserve configuration results and cached artifacts while only
its first uncached import performs one completed advisory read pass. The read barrier
requires overlapping operations, not a wall-time improvement. Source search order,
installed source fallback and missing or stale inputs must not replace authoritative
artifact loading. The observer distinguishes `Handle.read`'s libc `fread` from the
native importer's `read`; another I/O boundary needs equivalent observation.

The early reads neither open nor read a file that is not regular. The importer opens no
source, and for a module without `module` it opens no part but the `.olean`. A FIFO or an
endless device in such a place must therefore change nothing. One case puts the FIFO there
just before `open`, where a check of the path alone comes too early. A `.olean` or
`.ir.sig` that is a FIFO stops the importer too, so `configImportWarmupSafety` covers
those.
