#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
source ../remoteExecLazyReaderReplay/lib.sh

# A timeout other than the default enters the input hash of a saved trace (`RemoteSession.mixTimeout`), so these rows
# of a reader of a lazy tree with T.B's own blob lost run with the default timeout, 3600 s (LAKE_REMOTE_EXEC_TIMEOUT
# unset, rows `-t3600`), and with LAKE_REMOTE_EXEC_TIMEOUT=1234 (rows `-t1234`); each must give the same result with
# both. T.B's own blob lost: its olean blob deleted from the store, and T.B's `.olean`, `.ilean` and their `.hash` files
# from the tree before each reader of the lazy tree. A reader builds nothing and replays no record: it sends the
# service only `hello` and `materialize`, writes no trace, marker or `.nobuild` file, and fails with a message that
# names T.B, its held olean and `lake build T.B:olean`, the build that reruns T.B's record. Rows:
#   reverted-import-env, reverted-source-env, reverted-pack, reverted-import-shake, reverted-source-shake: T/A.lean or
#     T/B.lean edited, the reader (`lake env lean T/C.lean`, `lake pack` or `lake shake --force T.C`), the edit
#     reverted; three builds of T.C then replay T.B with no `run` and `lake build --no-build T.C` passes. With the blob
#     still lost, `lake env lean T/C.lean` fails in the same way; the build it names reruns T.B and fetches the seed's
#     olean, and the reader then passes.
#   current-env-retires: the reader of the tree as it was built, with a replay's answer set to misreport a digest
#     (FAKE_WRONG_OUTPUT_DIGEST): the reader fails in the same way, so it writes no marker and keeps the trace, and the
#     next build replays T.B with no `run`.
#   shake-import-setting-on-equals-off: a tree built with the setting off and one with it on, T.B's own blob lost (the
#     setting-off tree keeps its files), T/A.lean edited, `lake shake --force T.C`, the edit reverted, three builds of
#     T.C: the builds send the same runs and print the same results for T.A and T.B with the setting on as off.
# The fixture's files are not `module` files, so `lake shake --force` exits 1 with the setting off too.
export LAKE_REMOTE_EXEC_LAZY=1

# reader_lost LABEL TREE ARGS...: reader LABEL fails on T.B's lost olean, which it must fetch
reader_lost() {
  local label=$1 tree=$2
  drop_own_files "$tree"
  status_is nonzero reader_at "$@"
  reader_checks "$label"
  reader_message "$label" "$tree" T.B olean
}

# reverted_case NAME FILE READER: READER of the tree $W/NAME with FILE edited, then the revert and the builds.
reverted_case() (
  local name=$1 file=$2 reader=$3 tree=$W/$1 b i
  export FAKE_CAS="$W/$name-cas"
  fresh_chain "$name"
  b=$(remote_digest "$tree" T.B olean)
  test_cmd cp "$tree/$file" "$W/$name.orig"
  test_cmd rm -- "$FAKE_CAS/${b%%/*}"
  printf '\ndef readerEdit : Nat := 0\n' >> "$tree/$file"
  case $reader in
    env) reader_lost "$name-read" "$tree" env lean T/C.lean ;;
    pack) reader_lost "$name-read" "$tree" pack ;;
    shake) reader_lost "$name-read" "$tree" shake --force T.C ;;
  esac
  test_cmd cp "$W/$name.orig" "$tree/$file"
  for i in 1 2 3; do
    remote_build "$name-b$i" "$tree" T.C
    test_cmd_eq '' module_runs "$name-b$i"
    match_text 'Replayed T.B' "$W/$name-b$i.out"
    no_match_text 'Built T.B' "$W/$name-b$i.out"
  done
  service_at "$name-no-build" "$tree" build --no-build T.C
  reader_lost "$name-lost" "$tree" env lean T/C.lean
  remote_build "$name-fetch" "$tree" T.B:olean
  test_cmd_eq 'T.B!' module_runs "$name-fetch"
  files_match "$W/seed" "$tree" T.B:olean
  reader_at "$name-show" "$tree" env lean T/C.lean
  reader_checks "$name-show"
)

current_case() (
  local tree=$W/current b
  export FAKE_CAS="$W/current-cas"
  fresh_chain current
  b=$(remote_digest "$tree" T.B olean)
  test_cmd rm -- "$FAKE_CAS/${b%%/*}"
  FAKE_WRONG_OUTPUT_DIGEST=T.B:ilean reader_lost current-read "$tree" env lean T/C.lean
  remote_build current-run "$tree" T.B
  test_cmd_eq '' module_runs current-run
  match_text 'Replayed T.B' "$W/current-run.out"
)

ROOT_W=$W
for timeout in 3600 1234; do
  export W="$ROOT_W/t-$timeout"
  mkdir -p "$W"
  if [ "$timeout" = 3600 ]; then unset LAKE_REMOTE_EXEC_TIMEOUT; else export LAKE_REMOTE_EXEC_TIMEOUT=$timeout; fi
  echo "INFO: LAKE_REMOTE_EXEC_TIMEOUT=${LAKE_REMOTE_EXEC_TIMEOUT:-unset} W=$W"
  seed_chain
  row "reverted-import-env-t$timeout" reverted_case reverted-import T/A.lean env
  row "reverted-source-env-t$timeout" reverted_case reverted-source T/B.lean env
  row "reverted-pack-t$timeout" reverted_case reverted-pack T/B.lean pack
  row "current-env-retires-t$timeout" current_case
  row "reverted-import-shake-t$timeout" reverted_case reverted-shake-import T/A.lean shake
  row "reverted-source-shake-t$timeout" reverted_case reverted-shake-source T/B.lean shake
  for n in reverted-import reverted-source reverted-pack reverted-shake-import reverted-shake-source; do
    echo "INFO: t$timeout $n: reader runs: $(module_runs "$n-read" | tr '\n' ' ')| b1 runs: $(module_runs "$n-b1" | tr '\n' ' ')"
  done
  # The timeout reached the requests: each action of this setting's seed names it
  { grep -o '"timeoutSecs": [0-9]*' "$W/seed.requests.actions" || echo 'no timeoutSecs in the seed actions'; } | sort | uniq -c
done
export W=$ROOT_W
unset LAKE_REMOTE_EXEC_TIMEOUT

# shake_import LAZY: the shake reader of an edited import with the setting LAZY; prints the reader's exit and runs, and
# each build's runs and T.A/T.B lines
shake_import() (
  local lazy=$1 name=shake-l$1 tree=$W/shake-l$1 b status=0 i
  export LAKE_REMOTE_EXEC_LAZY=$lazy FAKE_CAS="$W/shake-l$1-cas"
  new_chain "$name"
  remote_build "$name" "$tree" T.C
  b=$(remote_digest "$tree" T.B olean)
  cp "$tree/T/A.lean" "$W/$name.orig"
  rm -- "$FAKE_CAS/${b%%/*}"
  if [ "$lazy" = 1 ]; then drop_own_files "$tree"; fi
  printf '\ndef readerEdit : Nat := 0\n' >> "$tree/T/A.lean"
  reader_at "$name-read" "$tree" shake --force T.C || status=$?
  echo "INFO: $name: shake exit $status; reader runs: $(module_runs "$name-read" | tr '\n' ' ')"
  cp "$W/$name.orig" "$tree/T/A.lean"
  for i in 1 2 3; do
    remote_build "$name-b$i" "$tree" T.C
    echo "INFO: $name-b$i: runs: $(module_runs "$name-b$i" | tr '\n' ' ')| lines: $(grep -oE '(Built|Replayed|Fetched) T\.[AB]' "$W/$name-b$i.out" | tr '\n' ' ')"
    module_runs "$name-b$i" > "$W/$name-b$i.runs"
    grep -oE '(Built|Replayed|Fetched) T\.[AB]' "$W/$name-b$i.out" > "$W/$name-b$i.lines" || true
  done
)
same_shake() {
  local i
  shake_import 0
  shake_import 1
  for i in 1 2 3; do
    test_cmd diff "$W/shake-l0-b$i.runs" "$W/shake-l1-b$i.runs"
    test_cmd diff "$W/shake-l0-b$i.lines" "$W/shake-l1-b$i.lines"
  done
  reader_checks shake-l0-read
  reader_checks shake-l1-read
  reader_message shake-l1-read "$W/shake-l1" T.B olean
}
row shake-import-setting-on-equals-off same_shake

finish_rows
