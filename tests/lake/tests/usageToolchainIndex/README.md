# The stored toolchain index

Rows of `Lake.Usage.ToolchainIndex` (`tci/` in the usage store). `rows.sh` holds them; `sN/test.sh` runs slice N, and
`CASES` runs a chosen subset (`CASES='reject_key gc' ./test.sh` in a slice's directory). Each row is a case of the
output (`=== <row>`, `FAILURE: <row>: <why>`). A row reads Lake only through `lake build -v`'s `toolchain index:`
lines, `lake usage index verify`, decision logs (`LAKE_USAGE_DECISIONS`) and the store's files; Lake has no switch for
them. `forge.lean` crafts blobs, `tci.py` reads and changes store files, `watch.py` watches the store with inotify.

| Row | Slice | What it shows |
| --- | --- | --- |
| `cold` | 1 | A build on an empty store finds none stored, saves one blob (the closure of `Lean`'s records) and one pointer that holds the blob's stamp now, a stamp whose status-change time lies more than 2 s before the pointer was written (the save hashed the blob only once its stamp had settled), and leaves no marker or temporary file. |
| `mapped_unhashed` | 1 | The build after a save, on that store, maps the blob without hashing it: it reports `mapped` and saves nothing, and the pointer keeps its inode and times (a hash would have written it again). |
| `equal_verify` | 1 | Row 4, the index's maps: `lake usage index verify` rebuilds the stored index from the record files for the views it holds and finds 0 differences, over the counts the save reported, and keeps the settled stamp. Control: a blob with one fault of each kind (a contributor left out, one added, a declarer count raised, a slot of no view) gives exit 1 and names each of the 4. |
| `equal_decisions` | 1 | Row 4, the fixture traces: three build steps of a package with a plain chain, a `module` chain and a probe make the same decisions, field for field, with the stored index (`mapped` at each step) and with none (`tci/` removed before each step), and no self-check differs; step 2 keeps Q.B and step 3 compiles it for a changed answer. |
| `equal_probe` | 1 | Row 4, the whole-`Lean` probe trace: Q.W looks up every constant its imports declare; its compile is self-checked against the stored index, and step 2 keeps it on at least 10000 questions, with and without the stored index. |
| `reject_tamper` | 2 | Row 2: a blob with one byte changed is rejected by `verify` (exit 2) and by the build, which indexes the records, saves a new blob, and maps it next time. |
| `reject_missing` | 2 | Row 2: a pointer to a missing blob, the same way. |
| `reject_key` | 2 | Row 2, a wrong header digest: a blob that holds the index of another key (`ToolchainIndex.key`) under this key's pointer, with a matching SHA-256, the same way. |
| `reject_format` | 2 | Row 2, a wrong format version: a blob whose region header has another version byte, with a matching SHA-256, is not mapped (`incompatible header`), the same way. |
| `gc` | 2 | A save removes an unnamed blob older than an hour and keeps an unnamed one ten minutes old. |
| `key_code` | 2 | The key binds the bytes of every file mapped into Lake: a preloaded library replaced at its path after the build started gives no key, and the build maps and saves nothing; the same copy left in place maps the stored index. `../usageToolchainIndexMapped` holds a replacement while Lake is stopped before `main`. |
| `stamp_rewrite` | 3 | Row 6: after a map kept a settled stamp, an in-place rewrite of the blob with its inode, size and modification time kept moves only the status-change time; `verify` and the build hash it again and reject it. |
| `stamp_fresh` | 3 | Row 6: a blob being written in place (the same bytes, every 0.1 s) has no settled stamp: `verify` verifies nothing, the build maps nothing and saves nothing, and maps it once the writes stop. |
| `concurrent_one` | 3 | Row 5: two builds at once in one checkout on an empty store both finish; one saves, the other maps that blob or indexes the records itself; one pointer, one sound blob, no marker left; every file renamed into place. |
| `concurrent_two` | 3 | Row 5: two checkouts sharing an empty store build at once; both finish, at least one saves, the other saves too or meets the marker; one pointer names a sound blob; every file renamed into place; a third build maps it. |
| `write_rule` | 3 | Row 5's write rule: a cold save, and a rejection that replaces the pointer and a damaged blob, write no file at its final name in place (inotify; hard links of the old files). |
| `digest` | 4 | Row 3: a toolchain with another compiler (`bin/lean` changed, then the toolchain build's steps 2 to 5) finds no index stored, saves its own beside the first, and each toolchain maps its own; `verify` passes for it. |
| `projection` | 4 | The key binds the manifest's projection of the records: a toolchain copy with one Lake module's record changed (compiler digest and Lake the same) finds none stored and saves its own. |
| `moved` | 4 | The same toolchain at another path has the same key: a build there maps the stored index with no self-check difference, and `verify` there finds no difference. |
| `cost` | 4 | Row 1 on this toolchain: on 3 modules importing `Lean` and on a 15-module tree shaped like machcsl-riscv's `Linux/Model/Draft`, each warm build maps the index and saves nothing, a warm no-op build costs at most 2 s, and the same one-module edit with no stored index costs at least 2 s more than with it (median of three warm edits). Prints every time, with a plain `lean` compile of the module. |
| `cost_r24` | none | Row 1 against r24's Lake, run only when named: the same builds by r24 (`TCI_BASELINE`: its root, a `.tar.zst` of it, or `gs://BUCKET/OBJECT#GENERATION`; `TCI_BASELINE_GITHASH`); a warm edit and a warm no-op build each cost at most r24's + 2 s. Fails as UNKNOWN without a baseline. |

`usageAnswer` holds row 4's synthetic traces: `Test.lean` computes each answer from the records and from the memo saved
as a stored index and mapped back, and `Rows.lean` decides each row with a new memo and with one seeded from the index
of the records before the edit; both must agree.
