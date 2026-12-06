#!/usr/bin/env bash
# resident-pid.sh <clientPid> [<logOffset>]: prints the pid of the process that runs the build of the `lake build`
# client <clientPid> (plan, "The client's log line"; dispatch://LINUX-2856/comment/2baa128e-21bb-42d9-9ef8-8921ac0f3e93).
#
# While the client runs, it prints the `builderPid` of the newest start line (`phase: "start"`) of the client log whose
# `clientPid` and `clientStartTime` (field 22 of /proc/<pid>/stat) are the live client's, so that an older build's line
# under a reused pid is never read. It polls every 50 ms for at most LAKE_RESIDENT_START_TIMEOUT (default 10) plus 5
# seconds, and stops early once the client has exited or an end line of the client lies past <logOffset>, whose
# `builderPid` it then prints. An end line carries no start time, so it reads end lines past <logOffset> alone: the log's
# byte size that the test recorded with `log_mark` before it started the client (0 where none is given). With no such
# line it prints the client's own pid, as a test of a fresh Lake takes it; under LAKE_RESIDENT=0 it prints the client's
# pid at once. A test calls it once the client's build has started, never while the test holds the build's barrier.
# The log is LAKE_RESIDENT_LOG, else `clients.log` of the private directory (`resident_log`).

source "$(dirname "${BASH_SOURCE[0]}")/resident-lib.sh"

usage() {
  echo "usage: resident-pid.sh <clientPid> [<logOffset>]" >&2
  exit 2
}
[ $# -ge 1 ] && [ $# -le 2 ] || usage
client=$1
offset=${2:-0}
[[ $client =~ ^[0-9]+$ ]] && [[ $offset =~ ^[0-9]+$ ]] || usage

if [ "${LAKE_RESIDENT:-}" = 0 ]; then
  echo "$client"
  exit 0
fi

log=$(resident_log)
secs=${LAKE_RESIDENT_START_TIMEOUT:-10}
[[ $secs =~ ^[0-9]+$ ]] || secs=10
start=$(proc_start_time "$client") || start=

# The builderPid of the newest start line of the live client, or nothing.
start_builder() {
  [ -f "$log" ] || return 0
  jq -R -r --argjson p "$client" --arg st "$start" '
    fromjson? | select(.phase == "start" and .clientPid == $p and (.clientStartTime | tostring) == $st)
    | .builderPid // empty' "$log" 2>/dev/null | tail -n 1
}

# The builderPid of the newest end line of the client past the offset, or nothing.
end_builder() {
  [ -f "$log" ] || return 0
  tail -c +$((offset + 1)) "$log" 2>/dev/null |
    jq -R -r --argjson p "$client" 'fromjson? | select(.phase != "start" and .clientPid == $p) | .builderPid // empty' \
      2>/dev/null | tail -n 1
}

limit=$((SECONDS + secs + 5))
while [ "$SECONDS" -lt "$limit" ]; do
  if [ -z "$start" ] || ! proc_alive "$client" "$start"; then
    # The client has exited: its end line past the offset, else its own pid
    builder=$(end_builder)
    echo "${builder:-$client}"
    exit 0
  fi
  builder=$(start_builder)
  [ -n "$builder" ] || builder=$(end_builder)
  if [ -n "$builder" ]; then
    echo "$builder"
    exit 0
  fi
  sleep 0.05
done
echo "$client"
