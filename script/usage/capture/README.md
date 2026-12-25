# Capture: a machcsl-riscv CI run built cold, with the truth of its outputs

A capture builds a CI run's base and head commits of `theorem-labs/machcsl-riscv` from clean with one Lean toolchain,
then the head a second time (the A/A build), in a builds Job. It keeps each build's records, whatever kinds the
toolchain writes, and the digests of every module's outputs. From those it writes `truth.tsv`: which modules kept their
source and still got other outputs (known-changed), and which compile differently twice (nondeterministic). The replay
(`lake usage replay`, task 2.2) decides the base's records against the head's and checks every verdict against this
truth: a module the decision keeps while it is known-changed is a wrong keep (the plan's soundness gate G2).

## Run it

```bash
script/usage/capture/submit.sh --run 50703316034 --rev 764f1d7afa76 --aa
```

`--run RUN` takes the run's base and head commits and its targets from the store of the LINUX-4034 chain harness
(`gs://theorem-build-io/out/linux/LINUX-4034/chain/tester/RUN/`), which holds runs 50703316034, 50704076149,
50701751475, 50701174177, 50028394843 and 50037287061. Any other pair of commits is `--base SHA --head SHA` with its
`--target`s. `--rev` is the lean4 commit whose toolchain builds; submit.sh takes the toolchain a release-integration
build of that commit uploaded (a `main` Job's first), or `--toolchain OBJECT@GENERATION#SHA256`; `--toolchain-from tree`
falls back to the commit's newest fast-loop tree, an incremental build of stage 1, when no release-integration build
uploaded one. Every build applies the compatibility overlay first (below; `--overlay BASE..TIP` picks another range).
`--patch DIR=FILE` applies a patch to a directory of every build's tree after Lake fetched the dependencies. The header
of `submit.sh` lists every option. A capture of other targets than the run's own, such as a slice, is its own corpus,
`RUN.tDIGEST`, and one with patches is `CORPUS.pDIGEST`.

submit.sh copies the toolchain and the two source archives into `in/linux/LINUX-2693/capture/` (a build Job reads no
`out/` object), stages `job.sh`, `truth.py`, `kernel_facts.py`, `overlay.py` and `inputs.json`, renders the Job
(`render.py`), dry-runs it on the manager and creates it in `builds-linux`. It prints a run directory with
`inputs.json`, `job.json` and `job-record.txt`. A source archive is the run's stored `git archive`, else the commit's
GitHub tarball, made flat (`--source-from github` always takes the tarball, under a name of its own). It refuses a
corpus already captured with that toolchain and overlay.

## What the Job does

`job.sh` downloads the toolchain and both sources by generation, and checks the toolchain's SHA-256 and each source's
size (zstd's frame checksums check the source bytes as they unpack), and the overlay's diffs by SHA-256. Each build
extracts its commit into one directory, `/scratch/capture/tree`, so that every build sees the same absolute paths,
applies the compatibility overlay (below), and runs the tree's own `tools/lb.sh TARGETS -v` with the toolchain first on
`PATH` and every cache off: no artifact cache, no remote cache, no remote execution, no build service. So every module
of each build is compiled in it. It then writes, under
`gs://theorem-build-io/out/linux/LINUX-2693/capture/CORPUS/REV12/OVERLAY12/`:

| Object | What it holds |
| --- | --- |
| `{base,head,head-aa}/records.tar.zst` | every file under the build directories with a record extension (`--exts`: `.qtrace`, `.qcontrib`, `.qtimes`, `.setup.json`, `.compile.json`, and the older `.usepack`, `.usage`, `.resolved`, `.usekey`, `.usekeyviews`, `.usebind`, `.bodyreads`, `.reads.json`), by its path in the tree |
| `{base,head,head-aa}/store.tar.zst` | the build's usage store (`LAKE_CACHE_DIR/usage/v1`, a new directory per build) without output blobs: `idx/`, `ctl/`, the entries the indexes name and the records each entry names |
| `{base,head,head-aa}/decisions.jsonl.zst` | the build's decision records (`LAKE_USAGE_DECISIONS`) |
| `{base,head,head-aa}/outputs.json` | per module: the SHA-256 of `.olean`, `.olean.server`, `.olean.private`, `.ilean`, `.ir`, `.ir.sig`, `.c` and of its messages, its source file's path and SHA-256, and Lake's local hash |
| `{base,head,head-aa}/result.json` | the build's exit code, times, source tree manifest (of the commit, before the overlay), the overlay's result (`overlay`: status, the Batteries commit the tree pins, lines rewritten, sites not placed), the pod's memory peak so far, and the counts of its records (read back from the archive), its store and its decisions; a build the overlay stopped reads its outputs, records, store and decisions `UNKNOWN: not built` |
| `{base,head,head-aa}/overlay-rewrite.json`, `batteries-pin.txt`, `overlay-N.log` | the checked rewrite's record of the tree's sites (below), the Batteries commit the tree pins, and what applying overlay commit N printed |
| `{base,head,head-aa}/build.log.zst`, `build-tail.log`, `module-times.tsv` | the build's log and Lake's module times |
| `{base,head,head-aa}/partial/` | when the pod is terminated mid-build (its deadline, or a delete): `build-tail.log` (the log's last 400 lines), `built.txt` (each `Built MODULE (TIME)` line of the log), `running.txt` (the lean processes running for over 5 min), `terminated-at.txt`, `cpu-usec.txt` and `proc-times.tsv` so far |
| `{base,head,head-aa}/cpu-usec.txt`, `proc-times.tsv`, `profile.txt` | the pod's CPU over the build (cgroup `usage_usec`: lean, Lake and the C compiler); each lean and clang process from `/proc`, once a second: kind, wall seconds, CPU seconds, source (Lake's module time minus its lean's wall time is Lake's own share); with `--profile MODULE`, that module's messages in the build log |
| `truth.tsv` | one line per module of either build (below); none for a capture of one side (`--phases head`), nor when the overlay stopped the base or the head |
| `summary.json` | the inputs, machine, toolchain, each build's result, the truth's figures (`none` for a capture of one side, `UNKNOWN` when the base or the head was not built) and the overlay's (`overlay`: identity, commits, each build's result and the sites not placed, summed over the builds); `status` is `ok` only when every build passed, every records archive holds records, no build kept a module and the overlay placed every site |
| `log.txt`, `timeline.txt` | the Job's own log |
| `edit/` | with `--edit FILE`: the edit build's objects, as a build's above, and `edit.json` (the file, its SHA-256 before and after) |

Each build's objects go up as the build ends. While a build runs, the pod's log shows Lake's last `[done/total]` every
2 min, with each lean process that has run for over 5 min (its elapsed seconds and source file): a build whose count
stops names the modules it waits on. `submit.sh --phases head` (or `base`) runs one side only, the corpus `CORPUS.hhead`:
a quick look at one tree, such as the errors its build reports, without the other side's build. `submit.sh --profile
MODULE` (the corpus `CORPUS.rDIGEST`) turns Lean's profiler on in that module's source (`set_option profiler true` and
`profiler.threshold 1000` after its imports): where a slow module's time goes. The toolchain itself is never changed,
since S1's Lake checks its `lean` against the toolchain manifest. Its outputs are not a run's truth: the profiled
module's source and messages differ.

## An edit build

`submit.sh --edit FILE` (the corpus `CORPUS.eDIGEST`, base phase needed) measures a build after an edit, such as an
edit of a widely imported file. After the base build, its tree and Lake cache stay, a comment line goes at the end of
FILE, and the same targets build again: the edit build, uploaded under `edit/` with the same figures as a build (wall
time in `timeline.txt`, `cpu-usec.txt`, `proc-times.tsv`, `module-times.tsv`, decisions). A comment changes no answer a
dependent reads, so a toolchain with the usage cutoff decides every dependent and can keep them all, while Lake without
it compiles every dependent again. The edit build's keeps are its measure, so they do not fail the capture; a failed
base build skips it.

## An edit series

`submit.sh --step NAME=DIFF` (repeat it; the corpus `CORPUS.sDIGEST`, base phase needed) measures an agent's series of
edits. After the base build (and the edit build, with `--edit`), each step's DIFF, a git diff with paths from the tree's
root, is applied to the same tree in order, and the targets build again with the same Lake cache: `step-NN-NAME/`
holds that build's objects, as a build's above, with the diff (`step.diff`) and `apply.log`. A step whose diff does
not apply ends the series and fails the capture. Each step's keeps are its measure, as the edit build's. The Job's
`--deadline` must cover every build: a deadline that stops a step leaves only its `partial/`.

## The compatibility overlay

A historical machcsl-riscv tree does not build on a toolchain whose `ModuleIdx` is an opaque handle. The overlay is
the commits of machcsl-riscv's `linux-2693/compat-overlay` since the main commit it starts from (`COMPAT-OVERLAY.md`
there). They change only types, so each adapted reader reads what it read before and the build asks the tree's own
questions. Each build applies them to its tree in order, after the KernelFacts package and before Lake reads the tree:

- The tree must pin the Batteries commit that the overlay vendors, the pin of the overlay's base; else the build stops
  `UNKNOWN`, not built.
- A commit that changes none of machcsl's own Lean sources (the vendored Batteries, its adaptation, the notes) applies
  as a patch (`git apply`); a patch that does not apply stops the build `UNKNOWN`.
- The commit that changes machcsl's own sources (its 19 `ModuleIdx` sites, the cherry-pick of 1d8fabd2) applies as a
  checked rewrite, `overlay.py rewrite`: each line the commit replaces is replaced in the same file wherever the line
  now is. A line of those files that still reads a module name or a module's entries in a site's shape, and that no
  replaced line and no `KNOWN_UNCHANGED` entry accounts for, is a site the rewrite cannot place: the tree is left as it
  was, the build stops before it runs, and `overlay-rewrite.json`, `result.json` and `summary.json` name the site by
  file and line. `overlay-rewrite.json` also names each site rewritten and where, and each site the tree lacks.

The overlay's identity, `OVERLAY12`, is the first 12 hex digits of the SHA-256 of its ordered commit list, one line
`SHA MODE` per commit, the rewrite's line also naming the SHA-256 of `overlay.py`: a change of the rewrite is another
overlay. The first submit of a range stores its diffs under `in/linux/LINUX-2693/capture/patches/` and its commit list
as `in/linux/LINUX-2693/capture/overlay/BASE-TIP.json`, from a clone of machcsl-riscv (`CAPTURE_MACHCSL_REPO`).
`overlay.py selftest` checks the rewrite on small trees.

## KernelFacts without the build service

machcsl builds `Linux.Image.KernelData` and the modules of its library (`KernelFacts`: KernelData, `Linux.Image.Data.*`,
`Linux.Model.InitramfsRecs`) from Lean sources that its `gen_KernelFacts` target makes online, through Buck2 on the
build service, which a capture Job's account (`session-job`) cannot reach: without help every module that imports them
fails. machcsl also builds them offline, from a package `.kernel-facts/{SHA256.json,src/}` in the tree, when
`MACHCSL_KERNEL_FACTS_OFFLINE=1` (its `tools/ut/verify_offline_kernel_facts.py` checks every file against SHA256.json
before it installs them). `submit.sh --kernel-facts` gives each build that package:

```bash
script/usage/capture/kernel_facts_submit.sh --commit SHA [--toolchain OBJ@GEN#SHA256]   # once per kernel-input digest
script/usage/capture/submit.sh --base SHA --head SHA --target ... --rev REV --kernel-facts
```

`--toolchain` is the Lean installation of the commit's `lean-toolchain` (the release whose short hash its object name
must hold), required when an action the producer runs uses the pinned Lean: since machcsl #6360 the dump and its
provenance check write and read Lean files through the module writer, which reads headers with it.

A package is keyed by the commit's kernel-input digest, the commit's own `tools/ut/materialize_kernel_lean.py`
`input_trace()`, so one package serves every commit with the same inputs. Both scripts read it from the files of the
commit's source archive that the digest reads (`kernel_facts.py subset`, extracted as `tar -x` does, under the umask), and
the Job checks it again on its full tree before it installs a package.

`kernel_facts_submit.sh` creates the producer Job (`kernel_facts.py produce`, run as `session-job` in machcsl's
`//platforms:ut` image, the image Buck2 runs those actions in). It runs, from the commit's own scripts and as
`tools/ut/BUCK` declares them, the actions of `//tools/ut:kernel_lean_sources`: the kernel build from the pinned source
archive (copied into `in/` from the object `tools/ut/fetch_kernel_source.py` imports), the initramfs records and the
dump, then `kernel_dump_provenance`'s checks and the commit's offline installer on the package. Its `manifest.json`
also says whether the vmlinux it built is the reference image's (`tools/linux/image-*/SHA256`). It writes under
`out/linux/LINUX-2693/kernel-facts/DIGEST/COMMIT12-TIME/`; `submit.sh` copies a package whose manifest says `ok` to
`in/linux/LINUX-2693/kernel-facts/DIGEST/kernel-facts.tar` and refuses `--kernel-facts` for a commit whose digest has
none. A capture with `--kernel-facts` is the corpus `CORPUS.kf`.

`kernel_facts.py pin` reads `tools/ut/BUCK` with Python's parser in each form machcsl has used: the kernel build of the
checkout (82705dbe), the build from the frozen snapshot behind the alias `kernel` (#6306, #6366), and the online graph of
a BUCK with `-c kernel_facts.offline` (`read_config` at its default); anything else it refuses. `kernel_facts.py
selftest` reads the three fixtures under `fixtures/kernel-facts/` and checks that each without its source pin is refused.

## The truth

`truth.py truth` compares each module's base outputs with its head outputs, and its head outputs with its A/A outputs:

| Column | Meaning |
| --- | --- |
| `class` | the first of `only-base`, `only-head`, `source-changed`, `unknown` (its source was not found), `nondeterministic` (its two head builds differ), `known-changed` (same source, other head outputs), `outputs-equal` |
| `source_changed` | whether its source file's bytes differ |
| `own_inputs_changed` | whether Lake's local hash differs (the module's inputs other than its imports: options, the files its library `needs`, ...); `UNKNOWN` when the toolchain's trace holds none |
| `outputs_equal`, `kinds_differ` | base against head, and the kinds that differ |
| `aa_equal`, `aa_kinds_differ` | head against A/A; `UNKNOWN` without `--aa` |
| `base_outputs`, `head_outputs`, `aa_outputs` | a digest of each build's outputs |
| `base_source`, `head_source` | the source file's SHA-256 in each build |

A module whose two head builds differ is nondeterministic and is never counted as known-changed, so never as a pass.
`summary.json` splits the known-changed modules by whether the A/A build agrees or lacks the module (all of them read
unknown without `--aa`), and by Lake's local hash.
Every figure distinguishes 0 from nothing read: a build with no module, a missing A/A build and a records archive that
holds no record or cannot be read each read `UNKNOWN`.

`truth.py selftest` builds small trees as Lake leaves them and checks each class, a planted one-byte change in one
output (caught as known-changed), the source lookup, and the `UNKNOWN` readings.

## Cost

A full cold build of machcsl-riscv took 1 h 42 min on 64 vCPUs and 2 h 25 min on 48 (the LINUX-4034 tester's builds
of run 50703316034), so a capture with its A/A build is about three of those. The default size is 60 CPUs, 240 GiB,
a 600 GiB scratch claim and 12 h on the on-demand class. A slice of a run (`--target`) takes a smaller size and
`--class spot`.
