# The usage key as an output of the compile action

Base: `fork/v4.36-cachehit-perf` = bf0d440857ed. All `UsageCutoff.lean` and `Module.lean` line numbers are in
`src/lake/Lake/Build/` at that commit. The D3 action contract is `linux-2693/service-reads` = 10d18c28abc6. No
prototype was built (builds run only in builds Jobs, and a prototype that can say anything is most of the
implementation). Inferences are marked [INFERENCE].

## Verdict

Sound. No field of the key needs anything that the action does not have or that the client cannot keep. The
heavy fields come from the action's own inputs and outputs. Three fields stay on the client: `local`, `input`
and `closure`. So do the checks that read other modules' keys. Those checks cost O(direct imports) with the
build memo. The key Lake writes stays byte-for-byte the v24 key of today. No reader changes.

The idea removes about 150 s CPU from the on-only cost of an all-cached F0 build. That is not enough for 1.05x
alone. I estimate 1.06–1.10x at head with it (section 4). I would do it, together with the next two cuts
(`sob.release`, the pack write).

## 1. Soundness: every field of the key

The writer is `Module.writeUsekey`, UsageCutoff.lean:2543–2604. The fields are at :2584–2594. The reader is
`FromJson UsekeySidecar`, :565–576.

| Field | Writer | Where it comes from today | From the action alone? |
|---|---|---|---|
| `version` | :2585 | constant `usekeyVersion` = 24 (:540) | Not needed: Lake writes the constant. |
| `usage` | :2586 | `Digest.ofBytes` (SHA-256, truncated; `ModuleUsage/Basic.lean`:83) of the `.usage` bytes, from the parse at :2554–2557 | **Yes.** Lean has the bytes it writes (`ModuleUsage.lean`:1682). |
| `local` | :2587 | `presetup.localTrace.hash`, Lake's trace of the module's local inputs | **No.** It is a Lake trace hash. To put it in the action, it would have to go into argv, and then the Buck2 rule and the INFRA-9385 fixture could not send the same action. **Stays client-side.** |
| `olean` | :2588 | XXH3-128 (`fileDigestOfBytes`, Basic.lean:91–93) of the module's `.olean`; on the remote path, from a second full read in `finishRemoteArtifacts` (Module.lean:3053–3058) | **Yes.** It is the action's own `-o` output. |
| `modsys` | :2589 | `modsysHash` (:1397–1460): for each closure module that is a module-system file (`oleanServer?` set), its name, its number of paths, and the XXH3 of each path of `toArrays.flatten` (olean, olean.server, olean.private, ir.sig, ir; `Lean/Setup.lean`:72), in `NameMap` order | **Yes.** `setup.json` gives the action the same `importArts` (Module.lean:3275–3279), and each of those files is an action input (`rewriteImportArts`, :3264; inputs :3318–3320). The memo and fact layers in `modsysHash` are caches only. |
| `closure` | :2590 | `closureHash` with `importedClosures?` (:1908–1924): a fold over the direct workspace imports (`directModules`, :1873), sorted, of each import's `closure` *as its current key records it* (`importUsage?`; for a module-system import, its `.usage`). It refuses if a non-module-system import's recorded closure is not the one that the compile computed from the `.olean` (`importedClosures`, `ModuleUsage.lean`:1644–1646, `importClosures` :918–937) | **No.** The folded values are other modules' keys, which are Lake-side state. A module-system file's closure is in its `.usage` only, "never in the `.olean`" (`ModuleUsage.lean`:944–946), and no `.usage` is an action input. **Stays client-side**: the fold and the check are O(direct imports), 0.2 s CPU on F0 (`wk.closure`). The action supplies `importedClosures`, which the check needs. |
| `extra` | :2575–2583 | For each `m` of the `.usage`'s `extra` that `findModule?` finds: `importUsage? m` must bind, and `importedDigests[m]` must equal that binding's `moduleDigest`. The entry is `[m, XXH3 of m's .olean, moduleDigest]` | **The values, yes.** The `.olean` of `m` is an action input, and `importedDigests[m]` is in the `.usage`. Each value equals today's whenever today's checks pass. **The checks stay client-side** (they need `m`'s key). |
| `importer` | :2592 | `UsageSidecar.importerJson` (:515–535), a projection of the parsed `.usage` | **Yes.** At `writeUsage` time (`ModuleUsage.lean`:1570–1682) Lean holds every field, and it writes them with the same encoders (`nameToJson` Basic.lean:361, `ToJson Digest` Basic.lean:215). |
| `input` | :2594 | `depTrace.hash`, Lake's input hash | **No.** It is a Lake trace hash. **Stays client-side.** |

These writer conditions are not fields, but each decides whether a key is written:

| Condition | Writer | Where it goes |
|---|---|---|
| Source identity stamp before hashing and after the compile | :2548–2553 | Client (one `stat`). |
| `.usage` covers the closure (`coversClosure`, :2148–2157) | :2559 | **Action.** Lean has `setup.importArts` and `digestedModules` (`ModuleUsage.lean`:954–957). It writes the refusal reason in the record. |
| `modsys` = `modsysBefore` (no module-system file changed during the compile) | :2563 | Client, **local path only**. A local compile reads files that can change. An action's input root cannot change, and the action digest names it. |
| No untrusted closure module, before and after (`untrustedBefore?` :2568, `untrustedClosureModule?` :2570) | | **Client.** It reads every closure module's key binding, which is Lake-side state. It costs O(direct imports) with the memo (`ub.untrusted` 10.2 s + `wk.untrusted` 0.5 s CPU on F0). |
| `closure` check, `extra` binding and digest | :2572–2581 | **Client**, O(direct imports + extras). |

**The key binds the exact import bytes that Lake handed.** Each action-made field is a function of the input
root and of Lean's outputs. Lake computes the action digest from that input root: the digests of the service
records, or of the by-path uploads (Module.lean:3265–3274). An action-cache hit therefore returns the key that
was computed over exactly those bytes. The trust is the same as for the `.olean` and `.usage`, which Lake already
takes from the action as they come. The `extra` `.olean` hash is now the hash of the handed bytes, which is
stricter than today: today Lake hashes the local file (:2583). The client refuses when the handed hash and the
local file's hash differ, so every key it accepts equals today's key.

**An importer's key still refuses while a closure module's key is unknown.** The client keeps both untrusted
checks with today's reasons (:2568–2571). It also keeps the `importUsage?` bindings that `closure` and `extra`
need. All of these run before the client writes the key.

**Read-time binding is unchanged.** Every reader binds `key.olean` to the local `.olean`: importers through
`readImportUsage?` (:1552–1556), the module's own verdict at :2702. A wrong `olean` therefore fails closed for
everyone. A wrong `usage` fails the module's own verdict (`readOwnUsage … expected? := key.usage`, :2713). A
wrong `modsys` or `extra` fails the own verdict (:2704, :2721–2728). The `importer` fields cannot be checked
without a parse. A lie in them is the same as a lie in the `.usage` today, and Lake trusts the `.usage` today.

No field ends the idea.

## 2. Where it is computed: inside `lean`

`lean --usage=FILE --usekey=FILE` writes the record after `writeUsage`. The code is a new
`ModuleUsage.writeUsekeyPart` beside `writeUsage` in `src/Lean/Util/ModuleUsage.lean`, called from
`Elab/Frontend.lean`:520–524. That call site already has `setup.importArts` (:377) and the `.olean` path.

Why inside `lean`, and not as a second step of the same action:

- Lean holds the `.usage` data in memory, so nothing is parsed. The importer projection is a second string that
  the same `*JsonInto` builders write. A second step would parse the `.usage` again.
- Lean holds the closure, which imports are module-system files (`setup.importArts`), and the imported digests.
  A second step would need a pure copy of `writeUsekey`, which today runs in `JobM` (`findModule?`, memo,
  `ContentHashes`).
- argv stays one `lean` command. The Buck2 rule and the INFRA-9385 fixture add one flag and one output. A
  second step needs a wrapper (`sh -c`, or `lake` in the input root) and more argv for both to copy.
- The local compile runs the same `lean` with the same flag, so local and service compiles share one writer.

Cost of this choice: Lean core now owns part of the key's format. Lean and Lake ship in one toolchain, and Lake
refuses a record whose part version it does not know.

## 3. Action contract change

On top of D3 (10d18c28abc6, Module.lean:2282–2306; `serviceReadsName` = `reads.json`, RemoteExec.lean:870):

- **argv**: whenever `--usage=<lib>/M.usage` is present, add `--usekey=usekey.part` right after it. The full
  argv is `lean <weak> <leanArgs> --usage=<lib>/M.usage --usekey=usekey.part <src> -o … -i … [-c …] [-b …]
  --setup setup.json --json --reads=reads.json`. `lean` rejects `--usekey` without `--usage` and `-o`.
- **outputs**: add `usekey.part` to `outs` before the existing sort (Module.lean:3309). Like `reads.json`, it
  has a fixed name in the input root. It sorts after `reads.json`. Lake's `remoteUsageFiles` (Module.lean:2050)
  gains `("usekey.part", "usekey.part", mod.usekeyPartFile)`.
- **format of `usekey.part`**: line 1 is a compact JSON header, sorted keys, no whitespace, then `\n`, then two
  raw segments whose byte lengths the header gives:
  `{"compact":N,"extra":[[m,olean,moduleDigest],…],"importedClosures":[[m,d],…],"importer":N,"modsys":"<hex>","olean":"<hex>","refused":null,"usage":"<hex>","version":1}`.
  The segments are:
  1. `importer`: the bytes of the `importer` object exactly as today's key embeds it. `own` and
     `importedClosures` are in `Name.quickCmp` order with duplicates removed, as `NameMap` gives them in
     :524–529. Lean's `own` comes in `compute` order (`ModuleUsage.lean`:437), so the port sorts it.
  2. `compact`: the usage index's compact record (`PrefilterUsage.encode`, UsageCutoff.lean:2944). Without it,
     `indexUsage` parses the `.usage` again (`compactUsageToWrite?` :3132–3136) and gives back most of the
     saving. The encoder and decoder move to Lean core, so that one definition remains.

  `extra` lists the `.usage`'s `extra` names in their order, duplicates included, as :2576 iterates them, for
  every name in `importArts`. On a refusal (`coversClosure`), `refused` holds the reason and both segments are
  empty.
- **Client composition** (one function, `Module.acceptUsekey`, which replaces `writeUsekey`). It parses only
  line 1. It runs the client checks from section 1. Then it writes, with no parse of the importer segment:
  `{"closure":C,"extra":E,"importer":` + segment + `,"input":"I","local":"L","modsys":M,"olean":O,"usage":U,"version":24}`.
  C, E, M, O and U are Lake's own `toJson` of the parsed header values. E keeps only the modules that
  `findModule?` finds. These are the bytes of `Json.mkObj fields |>.compress` today. The usage-index name is
  the same concatenation without `input` (today :2599 and Module.lean:2818–2823), so the name does not change.
  `KeptKey` keeps the compact segment in place of the parsed `UsageSidecar`.
- **The local path, the same way**: `buildLean` (Module.lean:2561–2591) passes `--usekey=<mod.usekeyPartFile>`,
  reads the file after the compile, and calls `acceptUsekey` with `modsysBefore? := some …` (the race guard) and
  `untrustedBefore?`. `finishRemoteArtifacts` (Module.lean:3044–3082) reads the materialized `usekey.part` and
  calls the same function with `modsysBefore? := none`. Both then pack as now (`packUsageRecords`) and remove the
  part file. `writeUsekey`, `importerJson`, `parseUsageBytes` on the writer path, and Lake's `PrefilterUsage`
  encoder are deleted.
- INFRA-9385's shared compile fixture and machcsl's Buck2 Lean rule add the flag and the output. A request that
  differs only misses the cache; it is never unsound.

## 4. What Lake stops doing on an all-cached build, and the saving

Measured step times (thread CPU summed over 9,313 modules, nothing executed). Run:
`/work/jobtpl-cachehit/runs/measure-3ff27753b07f.MCzyn0/partial/MA/warm-{on,off}-1.summary.json`. This is
CacheHitPerf's arm MA: the 020f base with the build memo and the arts memo, before `KeptKey`. The v5 runs (M5)
had no results in their run directories when I read them. On: 145.9 s wall, 804.3 s CPU. Off: 109.7 s wall,
448.5 s CPU. On-only CPU is 355.8 s.

Stops:

| Step | CPU (s) | Why it goes |
|---|---|---|
| `wk.parse` | 77.6 | No `.usage` parse on the client. |
| rest of `fin.writeUsekey` (122.3 − 77.6 parse − 10.3 modsys − 0.7 untrusted/closure) | ~30 of 33.7 [INFERENCE: not timed apart] | No `importerJson`, no two `compress` runs (:2595, :2599), no `coversClosure` walk. The header parse and the concatenation stay (~3 s). |
| `wk.modsys` | 10.3 | Lean hashes in the action. |
| `ub.modsys` (remote path) | 11.6 | There is no `modsysBefore` on the remote path. |
| `fin.arts` on − off | 24.8 | No full `.olean` read and hash in finish. The off path shows that the artifact hashes come cheap. |
| **Total** | **~150** | |

`indexUsage` was 66.0 s at MA. `KeptKey` (now in bf0d440857ed) removes most of it by reusing the writer's
parse. With this design there is no parse. The compact segment from the action keeps that saving.

Stays: the source stamps; `ub.untrusted` 10.2 and `wk.untrusted` 0.5; the closure fold and check 0.2; the
`extra` checks; `fin.readRecords` 3.2 and `fin.pack` 13.1 (the pack still holds the `.usage` and `.resolved`);
the `indexUsage` write; `sob.release` 36.1; the verdict-side `sob.*`. Importers still hash each `.olean` once per
build when they bind its key (:1552–1556), as today. One more output per module to materialize adds
[INFERENCE] about 1–2 s wall.

Wall: between MA on and off, each wall second cost 9.9 CPU seconds ((804.3 − 448.5) / (145.9 − 109.7)). The
average on rate is 5.5. So 150 s CPU is about 15–28 s wall. CacheHitPerf's estimate (140 s, ~25 s) falls in
that range. At MA, that is 145.9 s → 118–131 s against 109.7 s off: 1.08–1.19x. At head, per Main's figures
(about 260 s on-only CPU, 1.15–1.2x), about 110–120 s CPU remains [INFERENCE]: 1.06–1.10x. **Necessary, not
sufficient for 1.05.** The next cuts are `sob.release` (36 s) and the pack write (13 s).

Edit builds gain too. An executed module's key comes out of its action, so Lake does not parse or hash after
the compile. The cached modules gain as above.

## 5. Cost

Files:
- Lean core: `src/Lean/Util/ModuleUsage.lean` (`writeUsekeyPart`: importer projection with sorted
  `own`/`importedClosures`, `modsys` over `setup.importArts`, `extra` entries, `coversClosure`);
  `src/Lean/Util/ModuleUsage/Prefilter.lean` (new: `PrefilterUsage` encode/decode moved from Lake);
  `src/Lean/Elab/Frontend.lean` (call it after `writeUsage`); `src/Lean/Shell.lean` (`--usekey`, beside `'U'`
  at :345).
- Lake: `Build/UsageCutoff.lean` (`acceptUsekey`; delete `writeUsekey`, `importerJson`, the encoder; `KeptKey`
  holds compact bytes; `usekeyBefore` on the remote path keeps only the untrusted check); `Build/Module.lean`
  (`buildLean`, `remoteRunRequest` argv and outputs, `remoteUsageFiles`, `finishRemoteArtifacts`,
  `indexUsage`); `Config/Module.lean` (`usekeyPartFile`); `Build/RemoteExec.lean` (`serviceUsekeyName`);
  `src/lake/README.md` (contract).
- Outside: the INFRA-9385 fixture and machcsl's Buck2 rule (flag and output).

Tests, red first:
1. **Equality (red: the new Lake on a Lean without `--usekey` writes no keys).** Run the shared case table
   (usage-cutoff suites plus `remoteExec*`, local and service) and an F0 fresh build twice: once on bf0d440857ed
   and once on the new toolchain, each in a builds Job. Compare every module's `.usekey` from its pack, byte for
   byte, with `local` and `input` removed (the Lean githash in `local` differs between toolchains). Also compare
   the usage-index names and the compact records. Every key the old writer made must exist and be equal, and no
   extra key may appear. The control: plant one changed byte in one golden key; the compare must name that
   module.
2. **Planted action** (the remoteExec fake service gets a mode that rewrites `usekey.part`):
   (a) `refused` set; (b) one `importedClosures` digest changed; (c) one `extra` digest changed; (d) one `extra`
   `.olean` hash changed; (e) on the local path, header `modsys` ≠ `modsysBefore`. Each must write no key and log
   `usage cutoff: key M: none: …`. (f) The header `olean` changed: the key is written (the client does not read
   the `.olean`), and the next build must compile M ("describes another .olean") and treat M as untrusted in
   every importer. The control for each case: the same run without the plant keeps M.
3. An untrusted closure module (built with the cutoff off) still gives "has no usage key" refusals. The
   existing `usageCutoffMemo`, `SharedDep`, `CrossTree` and `LocalTrace` suites pass unchanged.
4. Lake's request for a fixture module equals the INFRA-9385 fixture byte for byte.
5. The F0 measurement: c-speed's procedure, 3 alternating runs on and off, all-cached and one-module edit.

Review: one cross-model reader (`sol`) on the soundness argument in section 1 and on `acceptUsekey`. One code
review on the Lean core port. Byte identity is the test's job, not the reviewer's.

Estimate [INFERENCE]: Lean core port 6–8 h; Lake changes and deletions 6–8 h; tests, harness and fixture update
8–12 h; Job iterations (toolchain build ~11 min each, suites, F0 runs) 6–10 h; review rounds 3–5 h. **30–45
agent-hours, about 3 days of wall time.**

## 6. Risks

- **Byte identity of the importer segment.** Order and duplicates in `own` and `importedClosures` (NameMap on
  the Lake side), duplicate `extra` names, name escaping. Test 1 catches each of these. If one cannot be
  matched, `acceptUsekey` refuses, and nothing becomes unsound.
- **Not enough alone.** The estimate is 1.06–1.10x at head (section 4).
- **Coupling.** Part of the key format moves into Lean core. A change to the importer view needs a Lean change.
  Lake checks the part `version`.
- **`findModule?` against `importArts`.** Lean lists the `extra` modules found in `importArts`, and Lake drops
  the modules it cannot find. Cells record `findable` apart from `importArts` (Module.lean:581), so a module
  that cannot be found is possible in principle [INFERENCE: rare]. Test 1 covers it.
- **No remote race guard for `modsys`.** This is sound only because an action's input root does not change and
  the action digest names it. The guard stays on the local path.
- **Lockstep with Buck2 and the fixture.** Every action digest changes once. That costs nothing here, because
  the release is a new toolchain. A rule that lags only misses the cache.
- **Unchanged gap, not new.** For a closure module that is not a module-system file, the untrusted check binds
  its key to the *local* `.olean`, not to the handed one. That is today's behaviour, and this design neither
  closes nor widens it.

Would I do it: **yes**, as the first of three cuts toward 1.05x (this design, then `sob.release`, then the pack
write). It removes the largest on-only block, the parse, the JSON and the second `.olean` read. Its soundness
rests on facts that can be checked: content addressing for the action's fields, and unchanged client checks
for everything that reads other modules' keys. Its main risk, byte identity, has a direct test.
