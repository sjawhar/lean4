# Controls of the reader matrix

Each control is a patch file `M<n>.patch` in this directory, applied to Lake (`src/lake/`) and built as a mutant Lake.
The mutant must fail every cell named below; its record lists every cell that it fails. A mutant runs only the faults
it targets, across all commands, with `MATRIX_CELLS` set to the regular expression given; a control of another test
runs that test's directory (`L22_TESTS`). The required cells of a fault are those of the rows that reach a reader-mode
fetch in it: `env`, `serve`, `pack`, `upload`, `shake-force`, and `shake` except under F7 and F12, where plain shake
stops at its checkNoBuild. The `--no-build` rows (`setup-file-nobuild`, `pack-nobuild`) and the build rows
(`build-file-off`, `setup-file-off`, `build-file-nobuild`) run without reader mode and are no control's required cells.
In the table, `\|` stands for `|`.

| Control | Change | Required cells | `MATRIX_CELLS` |
| --- | --- | --- | --- |
| M1 | `lake pack` runs its fetch in a build run: `runFetchMWithLockHeld` in place of `runHeldReader` | F2 and F7 `pack` cells | `^pack:F(2\|7):` |
| M6 | the reader check in `fetchOutputsAfter` removed, so that a failed fetch reaches the local fallback | F2 cells of `serve`, `pack`, `upload`, `shake`, `shake-force` | `^(serve\|pack\|upload\|shake\|shake-force):F2:` |
| M8 | `finalizeBuild`'s writes allowed in reader mode | the cell whose listing shows a `finalizeBuild` write in a reader run in the first full run with reader mode; if no run shows one, no guard is added, M8 is not run, and its record says so | named then |
| M15 | a reader replays, as at c180a1e4: in reader mode `fetchOutputsAfter` passes the record's replay, and `materializeHeldFiles?` skips its `getNoBuild` refusal when a replay is given | the lost-blob cells of F5, F8, F15 and F16, and the F13 and F14 cells but plain shake's | `^(env\|serve\|pack\|upload\|shake\|shake-force):F(5\|8):\|^(env\|serve\|pack\|upload\|shake\|shake-force):F1[56]:.*lost\|^(env\|serve\|pack\|upload\|shake-force):F1[34]:` |
| M17 | a reader that fails on a kept module whose blobs the service has: the smallest mutant that refuses such a module in reader mode | the blob-present cells of F15 and F17 | `^(env\|serve\|pack\|upload\|shake\|shake-force):F1[57]:c1:present` |
| M18 | a build that sends nothing for a lost blob: in build mode `materializeHeldFiles?` refuses the rerun as under `--no-build` | `kept_setup_case` of `../remoteExecLazyLost` (its capture holds no run of T.B) | none: `L22_TESTS=remoteExecLazyLost` |
| M19 | a build replay that keeps the record: the replay of a kept record retires nothing | `kept_setup_case` of `../remoteExecLazyLost` (T.B's saved trace keeps the record) | none: `L22_TESTS=remoteExecLazyLost` |
| M20 | `lake setup-file` loads its workspace with the Lake cache off (`setupFile` in `CLI/Serve.lean`: `let loadConfig := {loadConfig with lakeEnv.enableArtifactCache? := some false}`), so it sends a run for a `.olean` that the read Lake cache holds | `kept_setup_cached_case` (and `kept_setup_restored_case`) of `../remoteExecLazyLost` | none: `L22_TESTS=remoteExecLazyLost` |
| M21 | `BuildSpec.fetchForCli` without its `mod.restoreRecordedOutput arts ext` call, so `lake build M:olean` does not link the read Lake cache's entry into the build directory | `kept_setup_cached_case` and `kept_setup_package_on_case` of `../remoteExecLazyLost`; in the matrix, the recovery of the lost cells whose artifact is the cache entry (usage cutoff on, a cache the package writes, no LAKE_RESTORE_ARTIFACTS): F16 `c1` `rst` lac-{u,t,f}.pac-t and lac-t.pac-u, `rel` lac-t.pac-{u,t}, and `changedentry`, of `env`, `pack`, `upload`, `shake`, `shake-force` (31 cells) | `L22_TESTS=remoteExecLazyLost`; `^(env\|pack\|upload\|shake\|shake-force):F16:c1:(rst[.]lost[.](lac-[utf][.]pac-t\|lac-t[.]pac-u)\|rel[.]lost[.]lac-t[.]pac-[ut])` |
| M22 | the fetch's restore from the Lake cache removed: `Module.restoreFromCacheEntries` returns its input (`pure files`), so a build whose package restores every artifact sends a run for a held file that the cache holds | `kept_setup_restored_case` of `../remoteExecLazyLost`; in the matrix, the recovery of the lost cells whose artifact is the build-directory file and whose cache entry the package reads: F15 lac-{u,t,f}.pac-t and lac-t.pac-u (LAKE_RESTORE_ARTIFACTS=true), F16 `c1` `rst` lac-u.pac-u, of `env`, `pack`, `upload`, `shake`, `shake-force`, and F16 `c0` `rel` lac-t.pac-{u,t} of all six readers (37 cells) | `L22_TESTS=remoteExecLazyLost`; `^(env\|pack\|upload\|shake\|shake-force):F1(5:c1:lost[.](lac-[utf][.]pac-t\|lac-t[.]pac-u)\|6:c1:rst[.]lost[.]lac-u[.]pac-u)\|^(env\|serve\|pack\|upload\|shake\|shake-force):F16:c0:rel[.]lost[.]lac-t[.]pac-[ut]` |

The inventory guard of `../remoteExecLazyReaders/commands.txt` (a `reader` row that the matrix has no cells for fails
the matrix) is a guard, not a control.
