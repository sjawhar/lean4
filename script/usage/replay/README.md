# Replay: what the decision would have kept, checked against a capture's truth

The replay asks, of a captured pair of cold builds (`../capture/`), what the decision would have kept had the head build
found the base build's usage store, and checks every keep against the capture's truth. A keep of a module whose source
is the same in both builds and whose fresh head outputs differ from its base outputs (`known-changed`) is a wrong keep:
the soundness gate's replay control (G2) fails on one. A keep of a module whose two head builds differ
(`nondeterministic`) is listed and never counted as a pass.

## Run it

```bash
script/usage/replay/submit.sh --corpus capture/50703316034/REV12/OVERLAY12
```

`--corpus` is the capture's output prefix under `gs://theorem-build-io/out/linux/LINUX-2693/`. The repository, the
commits, the targets and the toolchain are the ones the capture's `summary.json` names: nothing here names a
repository. `--rule keep-all` judges the control arm that keeps every same-source module (it must flag every
known-changed module); `--plant KIND` reports one planted kind (default: every kind the capture planted). The header of
`submit.sh` lists every option. It prints a run directory with `inputs.json`, `job.json` and `job-record.txt`, and the
results go under `gs://theorem-build-io/out/linux/LINUX-2693/replay/CORPUS/RULE.pDIGEST/TIME/`.

The five runs of the gate (plan task 2.3) are captured on one command, then replayed:

```bash
script/usage/capture/corpora.sh --rev REV > corpora.tsv   # RUN, CORPUS, JOB per run
cut -f2 corpora.tsv | while read -r c; do script/usage/replay/submit.sh --corpus "$c"; done   # once the captures end
```

## The two phases

The decision reads the import parts and the files an entry's checks name, which a capture does not keep, so the
decision runs where the head build's tree is on disk, and the score runs anywhere:

| Phase | Where | Command | Writes |
| --- | --- | --- | --- |
| identities | the capture Job, after each build | `lake usage replay identities --out F` | each built module's compile identity and the fields it hashes, and a digest of its closure's records |
| decide | the capture Job, after the head build, with the base build's `store.tar.zst` extracted | `lake usage replay decide --base-store DIR --base-identities F --plant all --causes --commands --out F` | `head/replay-decisions.jsonl.zst`: one line per built module, decided as `lake build` decides it (`Module.replaySpec`, `Lake.Usage.decide` on the files on disk), with the self-check, the identity check against the module's `.qtrace`, and each planted kind's arm |
| score | the replay Job (`submit.sh`) | `lake usage replay score --decisions F --truth truth.tsv --times module-times.tsv --out DIR` | `summary.json`, `verdicts.tsv`, `report.txt`, `result.json` |

The capture still uploads the raw records and the base store, so a later offline re-decision needs no rebuild. A
`decide` or `identities` step that fails does not fail the capture: `result.json` and `summary.json` record its status,
exit code and last lines, and `summary.json`'s `replay.decisions` names the decisions only when `decide` ended ok.
`replay.py gate` refuses a capture whose decisions are missing or `UNKNOWN`, that ran no replay step, or that has no
truth, and `submit.sh` then prints `replay: UNKNOWN: <why>` and creates no Job. `decisions.jsonl` names the toolchain
githash and compiler digest it was decided with, and ends with an `end` line: `score` prints `UNKNOWN` for a file that
lacks either.

## The summary

| Field | What it holds |
| --- | --- |
| `population` | the truth's modules with the same source and outputs in both builds, by class |
| `decide` | kept, compiled, compiled by rule and by question kind, wrong keeps with their modules, nondeterministic keeps, modules no line decided |
| `wrong_keeps` | the judged rule's wrong keeps; `UNKNOWN` when the corpus has no known-changed module |
| `controls.keep_all` | whether keep-all flags every known-changed module |
| `controls.plants`, `controls.plant_detection` | per planted kind: `detected` `yes` (with the kind's questions dropped a known-changed module is kept: `first_module` and `first_question` name it and the question the real decision first failed on), `no` (a known-changed module first fails on the kind but none is kept with it dropped) or `UNKNOWN` (none first fails on it: no detection power for it in this corpus); the counts of each. Neither `no` nor `UNKNOWN` is a pass |
| `self_check` | the answers the head compiles recorded that the closure's records do not give (G6) |
| `identity_mismatches` | modules whose COMPILE identity is not their `.qtrace`'s |
| `closure` | modules whose closure's records changed from base to head; `decided no closure change` when none did |
| `native_libraries_only` | compiles whose only identity change is in loaded libraries (`dynlibs`, `plugins`) |
| `chain` | the critical path in ms over the head's module times: before, after the keeps, at the ceiling (every `outputs-equal` module kept), after reusable commands, and with the native-library-only compiles kept; the decision's share of compile time |
| `largest_trace`, `decision_cost`, `commands`, `only_cause` | the largest base trace a decision read with its decode and decision time; answer and decision seconds; commands a command reuse could take (`--commands`); compiles with one failing kind (`--causes`) |

`score` exits 0, 1 when the judged rule keeps a known-changed module (or keep-all misses one), and 3 with `UNKNOWN`.

## A fixture corpus

Nothing in the replay names a repository: `submit.sh` takes the repository, the commits, the targets and the
toolchain from the corpus's `summary.json`. To show it on a corpus of another repository, the question-trace demo
(`tests/lake/examples/usageDemo`) serves as one: run `tests/lake/tests/usageReplayDemo` with `REPLAY_EXPORT=1`, which
prints its corpus into its log, then

```bash
script/usage/replay/fixture.sh TEST_LOG fixture-usagedemo --rev REV --toolchain in/OBJECT@GENERATION#SHA256
script/usage/replay/submit.sh --corpus capture/fixture-usagedemo/REV12/fixture
```

`fixture.sh` writes the manifest in the capture's form, naming the demo as its repository, and uploads the corpus.

## Checks

- `tests/lake/tests/usageReplay`: `score` on synthetic decisions, with a wrong-keep row a score that takes every keep
  as right fails.
- `tests/lake/tests/usageReplayDemo`: all three commands end to end on the question-trace demo as its own repository.
- `capture-side-test.sh`: the capture's replay steps with a stand-in `lake`: a `decide` that fails or never ran is a
  counted `UNKNOWN` in the capture's summary, and the gate scores nothing; `CAPTURE_JOB_SH` runs it on another
  `job.sh` (a control).
- `replay.py selftest`: the gate's cases.
