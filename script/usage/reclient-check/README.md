# Real-reclient checks for remote reuse (LINUX-2693, plan task 4.21)

Remote compiles are reused only if reclient and a real Buildbarn worker keep what Lake binds in an action: the argv
(with `--require-runtime=R`), the environment Lake sets, and no stored result of a failed or local compile.
`reclient_check.py` drives the pinned reclient tools the way Lake's `Lake.RemoteExec.Reclient` does (bootstrap with
Lake's `RBE_*` settings, rewrapper with `runStaged`'s flags and staging) and reads back what reached the service.

## What runs where

- On the worker VM's host (needs `python3` and `tar`): `run-on-worker-vm.sh OUT`, with the settings below. It checks
  `SHA256SUMS`, runs the driver, and packs `OUT/s4-reclient-evidence.tar.gz`. It changes no worker configuration.
- In any pod: `python3 test_reclient_check.py` runs the driver against a fake reclient (needs `gcc`; no service).
- `procdump` is the action: `gcc -static -O2 -o procdump procdump.c`. It prints `/proc/self/cmdline` and
  `/proc/self/environ` as hex (and SHA-256 of named files), so a check depends on no tool of the worker image.

| Setting | Meaning |
| --- | --- |
| `RC_TOOLS` | directory with the pinned `bootstrap`, `reproxy`, `rewrapper`, `remotetool` |
| `RC_ENDPOINT` | `grpc://127.0.0.1:18980` (default) or `grpcs://…` (then the driver needs `--credentials-helper`) |
| `RC_INSTANCE` | REAPI instance, default `lean` |
| `RC_PLATFORM` | the worker's platform as Lake sends it; the pinned rewrapper adds `OSFamily=Linux`, so the worker must advertise it |
| `RC_SYSROOT` | the worker's Lean sysroot (for `lean --runtime-digest`, `--require-runtime`, compiles) |
| `RC_CHECKS` | comma list of checks, default all |
| `RC_EXPECT_INJECTED` | `NAME=VALUE` the worker is configured to add to every action (the item-8 control run) |
| `RC_LABEL` | the worker configuration used, recorded in `run.json` |
| `RC_HOST_CONFIG` | colon list of worker config files copied into the evidence (item 8's source lines) |

## The checks

Each check writes `checks/<check>/verdict.json` with its runs (Action and Command decoded from the CAS, the
action-cache state from `remotetool --operation=show_action`, the action log, what `procdump` saw). A check whose
control did not fire, or that could not read what it compares, is `UNKNOWN`, never `PASS`.

| Check | Shows | Control that must fire |
| --- | --- | --- |
| `identity` | hashes of image files and the runtime digest `lean --runtime-digest` measures on the worker (probe with `--remote_update_cache=false`) | (recorded, not judged) |
| `item8` | the variables the worker adds (`env -0` and `/proc/self/environ`, with and without an allowlist); through `env -i NAME=VALUE` only the requested remain | a planted variable is reported added; with `RC_EXPECT_INJECTED`, the worker's injected variable is seen and the launcher clears it |
| `argv` | the Command holds the argv byte for byte (spaces, quotes, an empty argument, non-ASCII, `--require-runtime=R`) and the process sees it | an unchanged repeat is a cache hit; one altered argument is another digest, executed, and seen |
| `env` | allowlisted variables reach the Command and the process unchanged (an absolute path under the exec root included), unlisted ones do not; `env -i` passes them exactly | a variable outside the request is reported in the Command and the process |
| `failed` | exit 1, exit 78, a lean type error and `lean --require-runtime=<other>` (78) leave no action-cache entry and run again; the probe's Action has `do_not_cache` and leaves none | the successful runs of the same shapes leave entries |
| `local` | no entry for a local result: `--exec_strategy=local` with `--remote_update_cache=false`, `remote_local_fallback` and `racing` on a platform no worker has, `remote_local_fallback` with the service unreachable; `remote` never runs locally | `--exec_strategy=local` with the default `remote_update_cache` uploads its result and the read sees it |

`summary.tsv` lists check, verdict, evidence, control verdict and control evidence. The exit status is 0 only when
every check passes.

## Phase 2: Lake through the same route (`phase2.py`)

One arm per run, since each needs its own worker configuration. The host toolchain (`--toolchain-dir`) and the
worker's sysroot must be the same Lean revision: Lake refuses a worker whose `lean --githash` differs. `--launcher` is
lake-launch; `--leaky-launcher` is the control built from `leaky_launcher.py`'s output (lake-launch keeping the
worker's environment).

| Arm | Worker configuration | Pass when | Control |
| --- | --- | --- | --- |
| `baseline` | unchanged | the build succeeds, Fix.ReadsEnv sees `S4RC_INJECTED` unset, its .olean equals a clean local build's | the build sent a probe and compiles |
| `injected` (check 6) | the runner adds `S4RC_INJECTED=set-by-worker` to every action | as `baseline` | with the leaky launcher the compile sees `set-by-worker` |
| `mixed` (check 7) | two runners, one platform, different runtimes | the build ends with every module built; no module line records a refused (78) compile; a refusal is followed by a new probe; a module refused at all 3 pinned attempts gets exactly one successful unpinned compile and no store record | at least one compile was refused |
| `exit78` (check 8) | unchanged | Fix.Exit78 is sent 3 times pinned and at most once unpinned, all exit 78; the build fails; Fix.Exit78 has no .olean and no store entry | the 8 leaf modules compiled |
| `keep` (r27's reuse) | unchanged | build, a new theorem in Fix.Base (unread by Fix.User), build again: no compile request for Fix.User, its decision is `keep` with the identity of its pinned compile in build 1, its trace holds the pinned runtime | a used edit (`base` becomes an Int) compiles Fix.User again and keeps nothing of it |
| `inactive` | none (the endpoint is a closed port; `LAKE_REMOTE_EXEC_FALLBACK=fail`) | the build fails, no compile goes through reclient, the usage store holds no record | a planted pinless record in a copy of the store is reported |
| `default` | unchanged; `phase2.py` copies `--launcher` to `<toolchain>/bin/lake-launch` for the arm and restores what was there | no `LAKE_REMOTE_EXEC_STATIC_LAUNCHER`: the build succeeds and every launched action staged that file's bytes | without the file, the build fails, sends no compile and names the path |

Every build also sets `LAKE_REMOTE_EXEC_LAUNCHER` to the decoy (`decoy_launcher.c`, built `gcc -static -O2`), as images
set that variable to the Python launcher. The build passes only if the decoy left no mark (`/tmp/s4rc-decoy-launcher-ran`,
or its text in the build log) and every action started through `tools/lake-launch` staged exactly the expected launcher's
bytes, read from the CAS: the Action, its Command and the input root under the working directory. Controls: each arm first
runs the decoy directly, and the mark checks must see it; in `baseline`, a build with the decoy as
`LAKE_REMOTE_EXEC_STATIC_LAUNCHER` must fail the staged-launcher check.
