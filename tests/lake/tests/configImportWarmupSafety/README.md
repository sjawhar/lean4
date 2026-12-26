# Configuration import safety

Run from the repository root with a complete matching installed toolchain:

```sh
LAKE=/absolute/toolchain/bin/lake bash tests/lake/run_test.sh tests/configImportWarmupSafety
```

Requires Bash, Python 3, `cc`, `realpath`, `seq`, Linux `/proc` and libc `RTLD_NEXT`
interposition. Other platforms print an explicit skip; no native observation runs
there. All generated and modified files stay in ignored `work/`, replaced on rerun.
The executable, headers, Lake oleans, sources and shared libraries must belong to
the same toolchain. The native harness links shared libraries so task interposition
remains visible; `-fPIC` prevents copy relocations of Lean's `-Bsymbolic` globals.

A gate holds real artifact reads until the loader coordinator is joining all its
live workers. The harness requests cancellation with `IO.cancel` and joins with
`IO.wait`. Artifact reads must finish and handles and worker tasks must be gone
before normal import or loader return. The cancellation case also checks the full
process descriptor count and forbids normal import.

Normal loading must evaluate the real module constants and import every generated
sidecar. Malformed private bytes must be read by both paths and rejected by the
normal importer; diagnostic filenames are not an acceptance condition. Deadlines
only prevent a hung observer and always fail the case. The observer tracks tasks
spawned by the loading coordinator, not every global runtime task. It distinguishes
`Handle.read`'s libc `fread` from the native importer's `read`; another I/O or
coordinator-join boundary needs equivalent observation.
