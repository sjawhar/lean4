# Controls of the reader matrix

Each control is a patch file `M<n>.patch` in this directory, applied to Lake (`src/lake/`) and built as a mutant Lake.
The mutant must fail every cell named below; its record lists every cell that it fails. A mutant runs only the faults
it targets, across all commands, with `MATRIX_CELLS` set to the regular expression given and `L22_TESTS` naming every
slice of the matrix (`remoteExecLazyReaderMatrix/s1` … `remoteExecLazyReaderMatrix/s14`; a slice that holds none of the
cells passes without running any); a control of another test runs that test's directory (`L22_TESTS`). The required
cells of a fault are those of the rows that reach a reader-mode
fetch in it: `env`, `serve`, `pack`, `upload`, `shake-force`, and `shake` except under F7 and F12, where plain shake
stops at its checkNoBuild. The `--no-build` rows (`setup-file-nobuild`, `pack-nobuild`) and the build rows
(`build-file-off`, `setup-file-off`) run without reader mode and are no control's required cells, but for M29, which
changes the restore of plain shake's checkNoBuild and `setup-file-nobuild`. The route-lake r25 line's M17, M18, M19,
M20, M22, M24, M25 and M27 changed the old usage cutoff's keeps and decision fetches, or required its cells; this line
has neither.
In the table, `\|` stands for `|`.

| Control | Change | Required cells | `MATRIX_CELLS` |
| --- | --- | --- | --- |
| M1 | `lake pack` runs its fetch in a build run: `packArchive` gives `runFetchMWithLockHeld` the build configuration `cfg` in place of `cfg.asReader` | F2 and F7 `pack` cells | `^pack:F(2\|7):` |
| M6 | the reader check in `Module.fetchHeldOutputs` removed (`if (← getHeldReader) then` becomes `if false then`), so that a reader's failed fetch reaches the local fallback | F2 cells of `serve`, `pack`, `upload`, `shake`, `shake-force` | `^(serve\|pack\|upload\|shake\|shake-force):F2:` |
| M8 | `finalizeBuild`'s writes allowed in reader mode | the cell whose listing shows a `finalizeBuild` write in a reader run in the first full run with reader mode; if no run shows one, no guard is added, M8 is not run, and its record says so | named then |
| M15 | a reader replays, as at c180a1e4: `Module.fetchHeldOutputs` without its reader check, so that a reader fetches with the record's replay, and `materializeHeldFiles?` skips its `getNoBuild` refusal in a reader's run when a replay is given | the lost-blob cells of F5, F8 and F16, and the F13 and F14 cells but plain shake's | `^(env\|serve\|pack\|upload\|shake\|shake-force):F(5\|8):\|^(env\|serve\|pack\|upload\|shake\|shake-force):F16:.*lost\|^(env\|serve\|pack\|upload\|shake-force):F1[34]:` |
| M21 | `BuildSpec.fetchForCli` without its `mod.restoreRecordedOutput arts ext` call, so `lake build +M:olean` does not link the read Lake cache's entry into the build directory | in the matrix, the recovery of the lost cells whose artifact is the cache entry (a cache the package writes, no LAKE_RESTORE_ARTIFACTS): F16 `rel` lac-t.pac-{u,t}, of `env`, `pack`, `upload`, `shake`, `shake-force` (they need a reference Lake) | `^(env\|pack\|upload\|shake\|shake-force):F16:c0:rel[.]lost[.]lac-t[.]pac-[ut]` |
| M26 | the reader message without its cause: `Module.logReaderMessages` drops `: {why}`, and the message keeps the module, the file and the build that it names | every cell whose (a) gives a cause: the `reader` cells of F1, F2, F4, F5, F7, F8, F9, F11 `down`, F12, F13, F14, and of F16 `lost`, and the F10 cells (the reader message after the integrity message) | `^(env\|serve\|pack\|upload\|shake\|shake-force):F([1-9]\|1[0-6]):` |
| M28 | a reader restores a module from a cache: in a reader's run (`getHeldReader`), `fetchModuleOutputs` takes a module that has no service record through its build job (`elabArts`), which restores it, under F14 from the mock shared cache alone | the F14 `absent` cells of `env` and `shake-force` (6: the readers whose walk reaches T.A, which has no trace there; `pack`, `upload` and `serve` walk only traced modules) | `:F14:` |
| M29 | a `--no-build` run reads nothing from the shared cache: `getArtifactsUsingCache?` returns before `readRemoteOutputs?` under `getNoBuild` (`unless remoteRead do return none` becomes `unless remoteRead && !(← getNoBuild) do return none`), so that under F14 plain shake's checkNoBuild and `lake setup-file --no-build` restore nothing, while a build, such as the first of each reference, still restores T.A from the mock | the F14 cells of `shake` and `setup-file-nobuild` (9, `setup-file-nobuild:F14:c0:native.cross` among them: their commands restore T.A themselves, and each cell asserts that both of its commands read T.A's mapping from the mock; the check of the reference's restore still passes) | `^(shake\|setup-file-nobuild):F14:` |

The inventory guard of `../remoteExecLazyReaders/commands.txt` (a `reader` row that the matrix has no cells for fails
the matrix) is a guard, not a control. So is F9's `hello-only` check: Lake's client refuses every request after a
refused or mismatched hello before it writes it (`RemoteExec.call`), so no change of the reader can make the fake see
one; only a change of the client can fail it.
