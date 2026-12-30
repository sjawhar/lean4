#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
source ../remoteExecLazyReaderReplay/lib.sh

# A reader whose toolchain probe fails with an error that only reclient's `rewrapper` reports, on its standard error,
# which ends in a newline. `lake env lean T/C.lean` in a tree whose T.B the service holds refuses the service, exits 1
# and prints the reader message of T.B's `.olean` on one line: `T.B: `, the file's path, the probe's error as the cause,
# then `run \`lake build +T.B:olean\``, as ../remoteExecLazyReaderMatrix/matrix.py's `reader-message` reads it. Rows:
#   empty-message: the action log has the status REMOTE_ERROR and an empty message, so the cause is rewrapper's
#     standard error, `rpc error: code = InvalidArgument desc = probe rejected by test`, and the command to run comes
#     right after it: a message that also says that rewrapper wrote no action log took the wrong branch.
#   no-action-log: rewrapper writes no action log; the cause is its standard error, `rewrapper: probe rejected by test`,
#     then that it wrote no action log.
export W LAKE_REMOTE_EXEC_LAZY=1
MATRIX="$HERE/../remoteExecLazyReaderMatrix/matrix.py"

# probe_row NAME LOG STDERR CAUSE: a tree NAME/tree that the service built with T.B held, then the reader with a
# `rewrapper` that copies LOG to its action log (none for `-`), prints STDERR and a newline on its standard error and
# exits 1; its reader message must give CAUSE.
probe_row() (
  local name=$1 log=$2 tree=$W/$1/tree status=0
  export PROBE_LOG= PROBE_STDERR=$3
  export LAKE_REMOTE_EXEC_RECLIENT_DIR="$W/$name/reclient"
  "$PYTHON" "$HERE/../remoteExecPromotedReplay/client.py" --install "$LAKE_REMOTE_EXEC_RECLIENT_DIR"
  fresh_chain "$name/tree"
  test_exp ! -e "$tree/.lake/build/lib/lean/T/B.olean"
  if [ "$log" != - ]; then
    PROBE_LOG="$W/$name/action.log"
    # client.py's own writer of action logs, for a failed remote action with the status LOG and no message
    "$PYTHON" -B - "$HERE/../remoteExecPromotedReplay/client.py" "$PROBE_LOG" "$log" <<'PY'
import runpy, sys
runpy.run_path(sys.argv[1])["action_log"](sys.argv[2], sys.argv[3], "STATUS_REMOTE_FAILURE", {"exitCode": 1})
PY
    cat "$PROBE_LOG"
  fi
  # The installed rewrapper is a link to client.py: remove it, so that the program below does not overwrite client.py
  rm "$LAKE_REMOTE_EXEC_RECLIENT_DIR/rewrapper"
  cat > "$LAKE_REMOTE_EXEC_RECLIENT_DIR/rewrapper" <<'PROGRAM'
#!/usr/bin/env bash
if [ -n "$PROBE_LOG" ]; then
  for arg in "$@"; do
    case $arg in --action_log=*) cp "$PROBE_LOG" "${arg#*=}"; break ;; esac
  done
fi
printf '%s\n' "$PROBE_STDERR" >&2
exit 1
PROGRAM
  chmod +x "$LAKE_REMOTE_EXEC_RECLIENT_DIR/rewrapper"
  service_at "$name/reader" "$tree" env lean T/C.lean || status=$?
  echo "INFO: $name: exit $status"
  test_exp "$status" = 1
  test_cmd "$PYTHON" "$MATRIX" reader-message "$W/$name/reader.stderr" --module T.B --facet olean \
    --cause "the build service is refused: $4"
)

row empty-message probe_row empty-message REMOTE_ERROR \
  'rpc error: code = InvalidArgument desc = probe rejected by test' \
  'rpc error: code = InvalidArgument desc = probe rejected by test; run `lake build +T.B:olean`'
row no-action-log probe_row no-action-log - 'rewrapper: probe rejected by test' \
  'rewrapper: probe rejected by test; rewrapper did not write an action log: '

finish_rows
