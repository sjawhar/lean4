Fixtures of `test_chain.py`.

- `capture-<commit>/`: the fixture project (`../project`) built in a builds-linux Job with the stage1 toolchain of that
  sjawhar/lean4 commit: `base` (BASE cold, cutoff on), `arm-all` (HEAD over the restored base, cutoff on), `arm-noop`
  (the same again), `fresh` and `fresh2` (HEAD cold, `LAKE_USAGE_CUTOFF_KEEP=false`). Each phase keeps its decision
  records (`.decisions.jsonl`), `.lake/module-times.tsv` and the SHA-256 of each file under `.lake/build`
  (`.digests`); `capture-9eaf71a2/` also keeps the `.usage` of every module of `base` and `fresh` (`.usage.json`).
  - `capture-c4a55b6c/`: linux-2693/usage-decide, decision record format 1; project without the body and table modules.
  - `capture-03b4c4ef/`: DR-1, format 3; project without the body and table modules.
  - `capture-9eaf71a2/`: DR-2, format 4; the project as it is now.
  - `capture-abbbfaf8/`: the first keyed head (the Sift session's K series `f3aaf2c9`, `.usage` 32, `.usekey` 33),
    with three more arms over the restored base, each with one key read whole (`arm-simp`, `arm-grind`, `arm-inst`:
    `LAKE_USAGE_KEYS_OFF`), and `fresh.usepacks.tar.zst`, the `.usepack` files of `Reader`, `ReaderMod` and `Other`
    from `fresh`, which the N-form heartbeat selection test reads.
- `whatran-50037287061-cut.jsonl`: 31 rows (20 names) of run 50037287061's `buck2-gate-what-ran-1` artifact,
  `candidate-what-ran.jsonl`.
- `usageKeys.causes`: `tests/lake/tests/usageKeys.causes` at DR-2.
- `gate-run-measure.json`, `gate-run-whatran.jsonl`: hand-written, in the shapes of `measure.py`'s `cutoff` output and
  Buck2's what-ran rows, for the fixture project's modules.
- `hb-noise/<Job>/<test>/{off,on}<i>.hbreport`: heartbeat reports of `tests/elab` files on DR-2's toolchain, each
  compiled as `tests/elab/run_test.sh` compiles it plus `-o` and `-DElab.async=false` (`off`) or also `--usage` (`on`), 3
  times a side (`simp1` once), from the Jobs `linux-l4034-hb-noise-222qb` (`grind_10160`, `simp1`),
  `linux-l4034-hb-noise3-7h7dl` (also `--threads=1`), `linux-l4034-hb-noise4-d2f9m` (address randomization off) and
  `linux-l4034-hb-noise5-v8dkb` (both), the last three `grind_10317`.
