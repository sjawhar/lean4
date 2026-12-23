# Helpers of the tests of the resident Lake process (`resident*` directories). Source it after `../common.sh`.
#
# `resident_setup` records the test's directory in `RESIDENT_TEST_DIR`, gives the test a private directory of its own
# under /tmp (`LAKE_RESIDENT_DIR`) and a pod directory of its own under /tmp (`LAKE_RESIDENT_POD_DIR`, which holds
# `pod.lock` and the registry `pod/<id>.json`), so that tests that run at once do not count each other's processes,
# and a client log: the run's `LAKE_RESIDENT_LOG` where the run sets one, else `produced.resident.log` in the test
# directory. A test that selects more directories makes them with `resident_new_dir` and `resident_new_pod_dir`, or
# names one it made with `resident_track_dir` and `resident_track_pod_dir`, so that the test tracks every directory it
# owns. Where the run sets `LAKE_RESIDENT=0`, `RESIDENT_OFF` is 1 and `resident_on` fails: each build then runs with
# the process off, `expect_resident` and `expect_local` assert `reason: off`, and `resident_end` asserts that no tracked
# pod registry and no tracked private directory holds a record, and that no secret of the test's own process ids exists.
#
# The test's processes are the `lake resident serve` processes and their start shells whose `--id` names a process id
# the test tracks (each id that names a file of a tracked directory), or whose environment names a tracked directory as
# `LAKE_RESIDENT_DIR` or `LAKE_RESIDENT_POD_DIR`. The exit trap stops them, each signal only to a pid whose start time
# (field 22 of /proc/<pid>/stat) is the one read, and after their exit removes only the test's own directories and the
# secrets of its own process ids; it never removes the uid's default directory, its `pod.lock` or the secret root.
#
# A build's end line is the line with no `phase`; `rline`, `rfield` and `builder_of` read end lines only, so they skip
# each start line (`phase: "start"`) that a client writes while a resident process runs its build. `resident-pid.sh`,
# beside this file, reads the start line of a running build; `log_mark` gives it the log offset. This file defines
# functions only, so that `resident-pid.sh` sources it too.

resident_setup() {
  RESIDENT_TEST_DIR=$PWD
  RESIDENT_OFF=0
  declare -gA CLIENT_OUTPUTS=()
  if [ "${LAKE_RESIDENT:-}" = 0 ]; then RESIDENT_OFF=1; fi
  RBUILDS=$(mktemp -d "${TMPDIR:-/tmp}/lake-resident-builds.XXXXXX")
  RTRACK=$RBUILDS/track
  mkdir "$RTRACK"
  : > "$RTRACK/dirs"
  : > "$RTRACK/pods"
  : > "$RTRACK/ids"
  trap resident_cleanup EXIT
  resident_new_pod_dir LAKE_RESIDENT_POD_DIR
  resident_new_dir LAKE_RESIDENT_DIR
  export LAKE_RESIDENT_DIR LAKE_RESIDENT_POD_DIR
  RLOG=${LAKE_RESIDENT_LOG:-$RESIDENT_TEST_DIR/produced.resident.log}
  export LAKE_RESIDENT_LOG=$RLOG
}

# resident_on: whether the run has the process on (each assertion about a live process runs only then)
resident_on() { [ "$RESIDENT_OFF" = 0 ]; }

# now_ms: the wall-clock time in milliseconds
now_ms() { date +%s%3N; }

# --- The test's directories and processes ---

# resident_track_dir DIR / resident_track_pod_dir DIR: DIR is a private directory / a pod directory of this test's
resident_track_dir() { printf '%s\n' "$1" >> "$RTRACK/dirs"; }
resident_track_pod_dir() { printf '%s\n' "$1" >> "$RTRACK/pods"; }

# resident_new_dir VAR / resident_new_pod_dir VAR: a new private directory / pod directory under /tmp, tracked, in VAR
resident_new_dir() {
  local d
  d=$(mktemp -d /tmp/lake-resident-test.XXXXXX)
  resident_track_dir "$d"
  printf -v "$1" '%s' "$d"
}
resident_new_pod_dir() {
  local d
  d=$(mktemp -d /tmp/lake-resident-pod.XXXXXX)
  resident_track_pod_dir "$d"
  printf -v "$1" '%s' "$d"
}

# Every directory the test tracks, private and pod, one per line.
resident_tracked_paths() { sort -u "$RTRACK/dirs" "$RTRACK/pods"; }

# resident_track_scan: adds to the test's process ids the id of each record, lock, exit status and pod entry in its
# directories. `rbuild` and `rwait` call it after each build, so an id stays known after its files are gone.
resident_track_scan() {
  local d f n
  [ -n "${RTRACK:-}" ] && [ -d "$RTRACK" ] || return 0
  while IFS= read -r d; do
    for f in "$d"/*.json "$d"/*.lock "$d"/*.exit "$d"/pod/*.json; do
      [ -e "$f" ] || continue
      n=${f##*/}
      n=${n%.*}
      if [[ $n =~ ^[0-9a-f]{32}$ ]]; then printf '%s\n' "$n"; fi
    done
  done < <(resident_tracked_paths) | sort -u - "$RTRACK/ids" > "$RTRACK/ids.new"
  mv "$RTRACK/ids.new" "$RTRACK/ids"
}

# stat_start_time: the start time (field 22) of the /proc/<pid>/stat line on stdin; the fields are counted after the
# command's closing parenthesis, since the command may hold spaces
stat_start_time() {
  local s f
  IFS= read -r s || return 1
  s=${s##*) }
  read -r -a f <<<"$s"
  [ -n "${f[19]:-}" ] || return 1
  printf '%s\n' "${f[19]}"
}

# proc_start_time PID: the start time of process PID
proc_start_time() { stat_start_time < "/proc/$1/stat"; } 2>/dev/null

# proc_alive PID [START]: process PID runs, is not a zombie, and (where given) has start time START
proc_alive() {
  local s f
  { IFS= read -r s < "/proc/$1/stat"; } 2>/dev/null || return 1
  s=${s##*) }
  read -r -a f <<<"$s"
  [ "${f[0]:-Z}" != Z ] || return 1
  [ -z "${2:-}" ] || [ "${f[19]:-}" = "$2" ]
}

# proc_stat_field PID N: field N of /proc/PID/stat (counted after the command's closing parenthesis, which may hold
# spaces)
proc_stat_field() { sed 's/.*) //' "/proc/$1/stat" | awk -v n="$2" '{ print $(n - 2) }'; }

# resident_signal SIG PID START: sends SIG to PID only while it runs with start time START
resident_signal() {
  if proc_alive "$2" "$3"; then kill "-$1" "$2" 2>/dev/null || true; fi
  return 0
}

# resident_owned_procs: one line `<pid> <start time> <serve|shell>` for each live process of this test's: a
# `lake resident serve` process (`serve`) or its start shell (`shell`, whose arguments end with the serve command), whose
# `--id` the test tracks or whose environment names a tracked directory as LAKE_RESIDENT_DIR or LAKE_RESIDENT_POD_DIR
resident_owned_procs() {
  local d pid i id kind owned st envs p argv=()
  resident_track_scan
  for d in /proc/[0-9]*; do
    pid=${d#/proc/}
    { mapfile -d '' -t argv < "$d/cmdline"; } 2>/dev/null || continue
    id='' kind=''
    for ((i = 1; i + 1 < ${#argv[@]}; i++)); do
      if [ "${argv[i]}" = resident ] && [ "${argv[i + 1]}" = serve ]; then
        if [ "${argv[i + 2]:-}" = --id ]; then id=${argv[i + 3]:-}; fi
        if [ "$i" = 1 ]; then kind=serve; else kind=shell; fi
        break
      fi
    done
    [ -n "$kind" ] || continue
    owned=0
    if [ -n "$id" ] && grep -qxF -- "$id" "$RTRACK/ids"; then owned=1; fi
    if [ "$owned" = 0 ]; then
      envs=$(tr '\0' '\n' 2>/dev/null < "$d/environ") || continue
      while IFS= read -r p; do
        if grep -qxF -e "LAKE_RESIDENT_DIR=$p" -e "LAKE_RESIDENT_POD_DIR=$p" <<<"$envs"; then owned=1; break; fi
      done < <(resident_tracked_paths)
    fi
    [ "$owned" = 1 ] || continue
    st=$(proc_start_time "$pid") || continue
    if proc_alive "$pid" "$st"; then printf '%s %s %s\n' "$pid" "$st" "$kind"; fi
  done
  return 0
}

# resident_still PROCS: the lines of PROCS (`resident_owned_procs`' shape) whose process still runs with that start time
resident_still() {
  local p st k
  while read -r p st k; do
    if [ -n "$p" ] && proc_alive "$p" "$st"; then printf '%s %s %s\n' "$p" "$st" "$k"; fi
  done <<<"$1"
  return 0
}

# resident_await_gone PROCS SECS: waits up to SECS seconds until no process of PROCS runs; sets RESIDENT_SURVIVORS
resident_await_gone() {
  local i
  RESIDENT_SURVIVORS=$1
  for i in $(seq $(($2 * 10))); do
    RESIDENT_SURVIVORS=$(resident_still "$RESIDENT_SURVIVORS")
    [ -n "$RESIDENT_SURVIVORS" ] || return 0
    sleep 0.1
  done
  return 1
}

# resident_stop_owned: stops every process of this test's: SIGTERM to each `serve` process (its start shell then
# records its status and exits), and after 5 s SIGKILL to each one left; fails where one still runs 5 s later
# (RESIDENT_SURVIVORS names them)
resident_stop_owned() {
  local procs p st k
  procs=$(resident_owned_procs)
  RESIDENT_SURVIVORS=
  [ -n "$procs" ] || return 0
  while read -r p st k; do
    if [ "$k" = serve ]; then resident_signal TERM "$p" "$st"; fi
  done <<<"$procs"
  resident_await_gone "$procs" 5 && return 0
  while read -r p st k; do resident_signal KILL "$p" "$st"; done <<<"$RESIDENT_SURVIVORS"
  resident_await_gone "$RESIDENT_SURVIVORS" 5
}

# stop_residents: stops every resident process of this test's (and their start shells), and waits for their exit
stop_residents() {
  resident_stop_owned || fail "resident processes still run 5 s after SIGKILL: $(tr '\n' ';' <<<"$RESIDENT_SURVIVORS")"
}

# The uid's default directory, the default private and pod directory, which holds the secret root.
resident_default_root() { printf '%s\n' "/tmp/lake-resident-$(id -u)"; }

# uncovered_base: a writable directory whose real path lies under none of /home, /root, /run/user and /tmp, the paths
# that Lake's check sandbox covers
uncovered_base() {
  local d
  for d in /var/tmp /dev/shm; do
    [ -d "$d" ] && [ -w "$d" ] || continue
    case "$(readlink -f "$d")/" in /home/*|/root/*|/run/user/*|/tmp/*) continue ;; esac
    echo "$d"
    return 0
  done
  return 1
}

# resident_remove_owned: removes the secret of each of the test's process ids and each tracked directory; of a tracked
# directory that is the uid's default directory or lies in it, only the files of the test's own process ids
resident_remove_owned() {
  local d id real default
  resident_track_scan
  default=$(resident_default_root)
  while IFS= read -r id; do
    if [ -n "$id" ]; then rm -f -- "$(resident_secret "$id")"; fi
  done < "$RTRACK/ids"
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    real=$(readlink -f -- "$d" 2>/dev/null) || real=$d
    case "$real" in
      "$default" | "$default"/* | /)
        while IFS= read -r id; do
          if [ -n "$id" ]; then rm -f -- "$d/pod/$id.json" "$d/$id.json" "$d/$id.lock" "$d/$id.exit"; fi
        done < "$RTRACK/ids"
        ;;
      *) rm -rf -- "$d" ;;
    esac
  done < <(resident_tracked_paths)
}

# resident_capture: once per run, before any process is stopped, prints each live `lake resident serve` of the test's
# pod with each thread's stat, wchan and syscall, the test's records and pod entries, and the idle logs that
# LAKE_RESIDENT_IDLE_LOG and RESIDENT_CAPTURE_LOGS (paths, space-separated) name: where a case fails on a slow start or
# exit, the threads show where the process waited.
resident_capture() {
  [ -z "${RESIDENT_CAPTURED:-}" ] && [ -n "${LAKE_RESIDENT_POD_DIR:-}" ] || return 0
  RESIDENT_CAPTURED=1
  local p t f
  echo "--- resident capture at $(now_ms) ms"
  for p in $(resident_serve_procs); do
    echo "process $p: $(cat "/proc/$p/stat" 2>/dev/null || echo gone)"
    for t in "/proc/$p/task"/*; do
      echo "  thread ${t##*/}: stat $(cat "$t/stat" 2>/dev/null || echo unreadable);" \
        "wchan $(cat "$t/wchan" 2>/dev/null || echo unreadable);" \
        "syscall $(cat "$t/syscall" 2>/dev/null || echo unreadable)"
    done
  done
  for f in "$LAKE_RESIDENT_DIR"/*.json "$LAKE_RESIDENT_POD_DIR"/pod/*.json; do
    if [ -f "$f" ]; then echo "$f: $(cat "$f" 2>/dev/null)"; fi
  done
  for f in ${LAKE_RESIDENT_IDLE_LOG:-} ${RESIDENT_CAPTURE_LOGS:-}; do
    if [ -f "$f" ]; then echo "$f:"; cat "$f"; fi
  done
  echo "--- end of resident capture"
}

# The exit trap: stops the test's processes, then, once all of them have exited, removes its files.
resident_cleanup() {
  local rc=$?
  set +e
  if [ "$rc" != 0 ]; then resident_capture; fi
  if [ -n "${RWATCH_PID:-}" ]; then kill "$RWATCH_PID" 2>/dev/null; fi
  if [ -n "${RTRACK:-}" ] && [ -d "$RTRACK" ]; then
    if resident_stop_owned; then
      resident_remove_owned
    else
      echo "cleanup: resident processes of this test still run after SIGKILL, so their files stay: $(tr '\n' ';' <<<"$RESIDENT_SURVIVORS")"
      if [ "$rc" = 0 ]; then rc=1; fi
    fi
  fi
  rm -rf "$RBUILDS"
  exit "$rc"
}

# The fixed root of the processes' secrets, which no setting moves and over which Lake's check sandbox mounts a tmpfs
# after every bind.
resident_secret_root() { printf '%s\n' "$(resident_default_root)/secrets"; }

# The secret file of the process whose id is given.
resident_secret() { printf '%s/%s\n' "$(resident_secret_root)" "$1"; }

# The pids of the resident processes whose records are in the test's directory (or in the directory given).
resident_pids() {
  local dir=${1:-$LAKE_RESIDENT_DIR} f
  for f in "$dir"/*.json; do
    [ -f "$f" ] || continue
    jq -r '.pid // empty' "$f" 2>/dev/null || true
  done
}

# resident_id_of PID [DIR]: the id of the record in DIR (default the test's private directory) whose `pid` is PID
resident_id_of() {
  local f
  for f in "${2:-$LAKE_RESIDENT_DIR}"/*.json; do
    [ -f "$f" ] || continue
    if [ "$(jq -r '.pid' "$f" 2>/dev/null)" = "$1" ]; then
      f=${f##*/}
      printf '%s\n' "${f%.json}"
      return 0
    fi
  done
  return 1
}

# resident_record PID: the path of the record in the test's private directory whose `pid` is PID; returns 1 (prints
# nothing) where none is
resident_record() {
  local id
  id=$(resident_id_of "$1") || return 1
  printf '%s\n' "$LAKE_RESIDENT_DIR/$id.json"
}

# resident_record_json PID: the content of that record, on one line; returns 1 (prints nothing) where none is
resident_record_json() {
  local f
  f=$(resident_record "$1") || return 1
  jq -c . "$f" 2>/dev/null
}

# resident_records: the names of the record files of the test's private directory, one per line
resident_records() { (cd "$LAKE_RESIDENT_DIR" && ls -- *.json 2>/dev/null) || true; }

# wait_rec_state FILE STATE SECS: waits up to SECS seconds until the private record FILE has `state` STATE; returns 1
# where it does not
wait_rec_state() {
  local i
  for i in $(seq $(($3 * 10))); do
    [ "$(jq -r '.state' "$1" 2>/dev/null)" = "$2" ] && return 0
    sleep 0.1
  done
  return 1
}

# wait_idle PID: waits up to 10 s until the record of process PID in the test's private directory reads `state` idle.
# A process sends a build's `exit` frame before it frees what the build held, and its record reads idle only once it
# has; fails where no record names PID or it does not read idle
wait_idle() {
  local id rec
  id=$(resident_id_of "$1") || fail "no record in $LAKE_RESIDENT_DIR names the process $1"
  rec=$LAKE_RESIDENT_DIR/$id.json
  wait_rec_state "$rec" idle 10 ||
    fail "the record of process $1 does not read idle within 10 s: $(cat "$rec" 2>/dev/null)"
}

# decided FILE PID: the idle log FILE (LAKE_RESIDENT_IDLE_LOG) holds an exit decision of process PID
decided() { jq -se --argjson p "$2" 'any(.[]; .pid == $p)' "$1" >/dev/null 2>&1; }

# hash_status: `lake resident status --hash` here, ended after 10 s, which prints one line `hash=<state> pieces=<n>`;
# sets HASH_STATE and HASH_PIECES, and fails on another output or exit status
hash_status() {
  local out
  out=$(timeout 10 "$LAKE" resident status --hash 2>&1) || fail "lake resident status --hash exited with $?: $out"
  [[ $out =~ ^hash=([a-z]+)\ pieces=([0-9]+)$ ]] ||
    fail "lake resident status --hash printed '$out', not one line hash=<state> pieces=<n>"
  HASH_STATE=${BASH_REMATCH[1]} HASH_PIECES=${BASH_REMATCH[2]}
}

# hash_in STATE...: `hash_status` reads one of the states given
hash_in() {
  local s
  hash_status
  for s in "$@"; do [ "$HASH_STATE" != "$s" ] || return 0; done
  return 1
}

# wait_hash SECS STATE...: waits up to SECS seconds until `lake resident status --hash` reads one of the states given.
# The process can write its Lake build's SHA-256s to its record after its record reads idle, and after they appear in
# it; once it reads `done`, no such write follows, so a case that edits the record waits for `done` first
wait_hash() {
  local secs=$1
  shift
  poll "$secs" hash_in "$@" ||
    fail "lake resident status --hash does not read $* within $secs s: hash=$HASH_STATE pieces=$HASH_PIECES"
}

# watch_value [DIR]: the watch's value in the reply of `lake resident status` in DIR (default the current directory),
# ended after 10 s: the value of its `watch=<value>` line (`setup` and `checking` while the background walk and
# check run, `on`, a fallback's reason, `unavailable`), `off` where the reply has no such line, and `none` where no
# process answers
watch_value() {
  local out
  out=$(cd "${1:-.}" && timeout 10 "$LAKE" resident status 2>/dev/null) || { echo none; return 0; }
  out=$(sed -n 's/^watch=\([^ ]*\) named=.*/\1/p' <<<"$out")
  echo "${out:-off}"
}

# wait_watch_on [DIR]: waits, for at most 60 s, until `watch_value DIR` reads `on`. The background walk and check
# run after a build that needs them (a process's first build, a new load, a covered root with no live watch), and a
# build that starts before the check has ended checks every module, so a case that asserts `watch: on`, a reuse or a
# kept store after such a build waits first. Returns at once with the process off, or with the watch off or
# unavailable; fails where the status does not read `on` within 60 s
wait_watch_on() {
  local dir=${1:-.} deadline v
  resident_on || return 0
  deadline=$(($(now_ms) + 60000))
  while :; do
    v=$(watch_value "$dir")
    case $v in on | off | unavailable) return 0 ;; esac
    [ "$(now_ms)" -lt "$deadline" ] || fail "lake resident status in $dir does not read watch=on within 60 s: watch=$v"
    sleep 0.2
  done
}

# resident_serve_procs [POD]: the pids of the live `lake resident serve` processes (not their start shells) whose
# environment names POD (default the test's pod directory) as LAKE_RESIDENT_POD_DIR
resident_serve_procs() {
  local pod=${1:-$LAKE_RESIDENT_POD_DIR} d envs argv=()
  for d in /proc/[0-9]*; do
    { mapfile -d '' -t argv < "$d/cmdline"; } 2>/dev/null || continue
    [ "${argv[1]:-}" = resident ] && [ "${argv[2]:-}" = serve ] || continue
    envs=$(tr '\0' '\n' 2>/dev/null < "$d/environ") || continue
    grep -qxF "LAKE_RESIDENT_POD_DIR=$pod" <<<"$envs" || continue
    proc_alive "${d#/proc/}" || continue
    printf '%s\n' "${d#/proc/}"
  done
  return 0
}

# resident_serve_pid ID: the pid of the live `lake resident serve --id ID` process (not its start shell)
resident_serve_pid() {
  local d argv=()
  for d in /proc/[0-9]*; do
    { mapfile -d '' -t argv < "$d/cmdline"; } 2>/dev/null || continue
    if [ "${argv[1]:-}" = resident ] && [ "${argv[2]:-}" = serve ] && [ "${argv[3]:-}" = --id ] &&
      [ "${argv[4]:-}" = "$1" ] && proc_alive "${d#/proc/}"; then
      printf '%s\n' "${d#/proc/}"
      return 0
    fi
  done
  return 1
}

# resident_watch_start [POD]: in the background, samples the resident processes of pod POD (`resident_serve_procs`)
# every 50 ms, for at most 10 minutes, until `resident_watch_stop`, which fails where a sample held more than one
resident_watch_start() {
  local pod=${1:-$LAKE_RESIDENT_POD_DIR}
  RWATCH=$(mktemp "$RBUILDS/watch.XXXXXX")
  (
    set +e
    for _ in $(seq 12000); do
      [ ! -e "$RWATCH.stop" ] && [ -d "$RBUILDS" ] || break
      p=$(resident_serve_procs "$pod" | tr '\n' ' ')
      if [ "$(wc -w <<<"$p")" -gt 1 ]; then printf '%s\n' "$p" >> "$RWATCH"; fi
      sleep 0.05
    done
  ) &
  RWATCH_PID=$!
}
resident_watch_stop() {
  touch "$RWATCH.stop"
  wait "$RWATCH_PID" 2>/dev/null || true
  RWATCH_PID=
  if [ -s "$RWATCH" ]; then
    fail "two resident processes of the pod ran at once: $(sort -u "$RWATCH" | tr '\n' ';')"
  fi
}

# lock_held FILE: whether a process holds a `flock` on FILE
lock_held() {
  "${PYTHON:-python3}" -c 'import fcntl, sys
with open(sys.argv[1], "a") as f:
    try: fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError: sys.exit(0)
sys.exit(1)' "$1"
}

# --- The pod registry (`<podDir>/pod/<id>.json`) ---

# pod_phase FILE: the admission phase (`reserved`, `admitted` or `retiring`) of the pod entry FILE, or nothing
pod_phase() { jq -r '.phase // empty' "$1" 2>/dev/null || true; }

# not_admitted ENTRY: the pod entry file ENTRY is gone, or its phase is not `admitted`
not_admitted() { [ "$(pod_phase "$1")" != admitted ]; }

# pod_reserved_id [POD]: the id of a pod entry of POD (default the test's) whose phase is `reserved`; fails where none is
pod_reserved_id() {
  local f
  for f in "${1:-$LAKE_RESIDENT_POD_DIR}"/pod/*.json; do
    [ -f "$f" ] || continue
    if [ "$(pod_phase "$f")" = reserved ]; then
      f=${f##*/}
      printf '%s\n' "${f%.json}"
      return 0
    fi
  done
  return 1
}

# pod_entry_ok POD ID DIR: the pod entry POD/pod/ID.json exists, names DIR's real path as its private directory, and
# locates the private record DIR/ID.json (each `.json` path it names is that record); neither holds process ID's secret
# (read with `grep -f`, so the secret is in no argument and is never printed)
pod_entry_ok() {
  local pod=$1 id=$2 dir entry rec secret
  dir=$(readlink -f -- "$3")
  entry=$pod/pod/$id.json
  rec=$dir/$id.json
  [ -f "$entry" ] || fail "no pod entry $entry"
  [ -f "$rec" ] || fail "the pod entry $entry: no private record $rec"
  jq -e --arg id "$id" --arg dir "$dir" --arg rec "$rec" '
    .id == $id and .dir == $dir and all(.. | strings | select(endswith(".json")); . == $rec)' "$entry" >/dev/null ||
    fail "the pod entry $entry does not locate $rec: $(cat "$entry")"
  jq -e --arg id "$id" '.id == $id' "$rec" >/dev/null || fail "the private record $rec names another id"
  secret=$(resident_secret "$id")
  if [ -s "$secret" ] && grep -qF -f "$secret" "$entry" "$rec"; then
    fail "the pod entry $entry or the private record $rec holds the secret of process $id"
  fi
}

# registry_in_pod_only DIR: where DIR is both a private directory and a pod directory, the registry lies in DIR/pod
# alone: each DIR/*.json is a private record (no `phase`), each DIR/pod/*.json a pod entry, and no other `.json` exists
registry_in_pod_only() {
  local f
  for f in "$1"/*.json; do
    [ -f "$f" ] || continue
    jq -e 'has("phase") | not' "$f" >/dev/null || fail "a pod entry outside $1/pod: $f"
  done
  for f in "$1"/pod/*.json; do
    [ -f "$f" ] || continue
    jq -e 'has("phase")' "$f" >/dev/null || fail "$f, in the registry $1/pod, has no phase"
  done
  f=$(find "$1" -mindepth 2 -name '*.json' ! -path "$1/pod/*")
  [ -z "$f" ] || fail "registry files outside $1/pod: $f"
}

# --- Builds and their log lines ---

# Waits up to $2 seconds (default 5) for process $1 to end; fails if it still runs.
wait_gone() {
  local pid=$1 secs=${2:-5} i
  for i in $(seq $((secs * 10))); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
  done
  echo "process $pid still runs after $secs s"
  return 1
}

# rbuild_bg [NAME=VALUE ...] -- <lake build args>: runs `$LAKE build <args>` (with the given environment) in the
# background. Sets RB_PID (the client's pid) and RB_OUT (a file of its stdout and stderr). Collect it with
# `rwait <pid>`.
rbuild_bg() {
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  RB_OUT=$(mktemp "$RBUILDS/out.XXXXXX")
  if [ ${#envs[@]} -gt 0 ]; then
    env "${envs[@]}" "$LAKE" build "$@" >"$RB_OUT" 2>&1 &
  else
    "$LAKE" build "$@" >"$RB_OUT" 2>&1 &
  fi
  RB_PID=$!
}

# rwait PID: waits for client PID and sets RB_EXIT. Never fails the script: the caller asserts.
rwait() {
  set +e
  wait "$1"
  RB_EXIT=$?
  set -e
  resident_track_scan
}

# rbuild [NAME=VALUE ...] -- <lake build args>: `rbuild_bg`, then `rwait`; sets RB_PID, RB_OUT and RB_EXIT.
rbuild() { rbuild_bg "$@"; rwait "$RB_PID"; }

# rshow: prints the last build's output (RB_OUT) and its client's line
rshow() {
  echo "--- output of client $RB_PID (exit $RB_EXIT)"; cat "$RB_OUT"
  echo "--- line of client $RB_PID: $(rline "$RB_PID")"
}

# poll SECS CMD [ARG ...]: runs CMD every 0.1 s, for at most SECS seconds, until it succeeds; returns 1 where it never
# does
poll() {
  local seconds=$1 i
  shift
  for i in $(seq $((seconds * 10))); do
    if "$@"; then return 0; fi
    sleep 0.1
  done
  return 1
}

# not_running PID: process PID has ended
not_running() { ! kill -0 "$1" 2>/dev/null; }

# wait_file PATH SECS: waits up to SECS seconds for PATH to exist; returns 1 where it does not
wait_file() { poll "$2" test -e "$1"; }

# await_client PID SECS: waits up to SECS seconds for the background client PID, then sets RB_EXIT; past the
# deadline it kills the client and fails.
await_client() {
  if ! poll "$2" not_running "$1"; then
    kill -KILL "$1" 2>/dev/null || true
    rwait "$1"
    fail "client $1 still ran after $2 s"
  fi
  rwait "$1"
}

# start_build [NAME=VALUE ...] -- ARGS: `rbuild_bg`, keeping the client's output file in CLIENT_OUTPUTS for `collect`
start_build() {
  rbuild_bg "$@"
  CLIENT_OUTPUTS[$RB_PID]=$RB_OUT
}

# collect PID: `await_client PID 120` for a client of `start_build`; sets RB_PID and RB_OUT to that client's
collect() {
  await_client "$1" 120
  RB_PID=$1
  RB_OUT=${CLIENT_OUTPUTS[$1]}
  unset "CLIENT_OUTPUTS[$1]"
}

# build [NAME=VALUE ...] -- ARGS: `start_build`, then `collect`
build() { start_build "$@"; collect "$RB_PID"; }

# want_exit CODE: the last build exited CODE; else prints its output and fails
want_exit() {
  if [ "$RB_EXIT" != "$1" ]; then cat "$RB_OUT"; fail "client $RB_PID: want exit $1, got $RB_EXIT"; fi
}

# The end line of client $1 (the last one with that clientPid), or nothing. A start line (`phase: "start"`) is not one.
rline() {
  [ -f "$RLOG" ] || return 0
  jq -c --argjson p "$1" 'select(.clientPid == $p and .phase != "start")' "$RLOG" 2>/dev/null | tail -n 1
}

# Field $2 of client $1's log line (`null` where it has no line).
rfield() {
  local l
  l=$(rline "$1")
  if [ -z "$l" ]; then echo null; else jq -r --arg f "$2" '.[$f]' <<<"$l"; fi
}

fail() {
  echo "FAIL: $*"
  resident_capture || true
  exit 1
}

# expect_resident <client pid>: a resident process handled the build (with the process off: `reason: off`).
expect_resident() {
  local h r
  h=$(rfield "$1" handled) r=$(rfield "$1" reason)
  if ! resident_on; then
    [ "$h" = local ] && [ "$r" = off ] || fail "client $1: want handled local, reason off; line: $(rline "$1")"
  else
    [ "$h" = resident ] || fail "client $1: want handled resident; line: $(rline "$1")"
  fi
}

# expect_local <client pid> <reason>: the client built locally for <reason> (with the process off: `reason: off`).
expect_local() {
  local h r want=$2
  resident_on || want=off
  h=$(rfield "$1" handled) r=$(rfield "$1" reason)
  [ "$h" = local ] && [ "$r" = "$want" ] || fail "client $1: want handled local, reason $want; line: $(rline "$1")"
}

# expect_new <client pid> <true|false>: the client's line says whether its build started a new process
expect_new() {
  [ "$(rfield "$1" newProcess)" = "$2" ] || fail "client $1: want newProcess $2; line: $(rline "$1")"
}

# The builder's pid of client $1's finished build, from its end line.
builder_of() {
  rfield "$1" builderPid
}

# resident_log: the client log that a `lake build` of this shell appends to: LAKE_RESIDENT_LOG (`resident_setup` sets
# it), else `clients.log` of the private directory (LAKE_RESIDENT_DIR, else `$XDG_RUNTIME_DIR/lake-resident`, else the
# uid's default directory). `resident-pid.sh` reads this log.
resident_log() {
  if [ -n "${LAKE_RESIDENT_LOG:-}" ]; then printf '%s\n' "$LAKE_RESIDENT_LOG"
  elif [ -n "${LAKE_RESIDENT_DIR:-}" ]; then printf '%s\n' "$LAKE_RESIDENT_DIR/clients.log"
  elif [ -n "${XDG_RUNTIME_DIR:-}" ]; then printf '%s\n' "$XDG_RUNTIME_DIR/lake-resident/clients.log"
  else printf '%s\n' "$(resident_default_root)/clients.log"
  fi
}

# log_mark: the byte size of the client log (0 where it does not exist yet). A test records it before it starts a
# client and passes it to `resident-pid.sh` as the offset past which that client's end line lies.
log_mark() {
  local log
  log=$(resident_log)
  if [ -f "$log" ]; then stat -c %s -- "$log"; else echo 0; fi
}

# resident_end: with the process off, asserts that no tracked pod registry and no tracked private directory holds a
# record, a lock or an exit status, and that no secret of the test's process ids exists.
resident_end() {
  local d f id
  if resident_on; then return 0; fi
  resident_track_scan
  while IFS= read -r d; do
    for f in "$d"/pod/*.json; do
      if [ -e "$f" ]; then fail "a pod entry exists with the process off: $f"; fi
    done
  done < "$RTRACK/pods"
  while IFS= read -r d; do
    for f in "$d"/*.json "$d"/*.lock "$d"/*.exit; do
      if [ -e "$f" ]; then fail "a record exists with the process off: $f"; fi
    done
  done < "$RTRACK/dirs"
  while IFS= read -r id; do
    if [ -n "$id" ] && [ -e "$(resident_secret "$id")" ]; then fail "the secret of process $id exists with the process off"; fi
  done < "$RTRACK/ids"
  return 0
}

# peak_kib FILE CMD [ARG ...]: runs CMD, writes to FILE the peak resident size of CMD and of the children that it
# waited for (`ru_maxrss` of `wait4`, in KiB), and exits with CMD's status
peak_kib() {
  "${PYTHON:-python3}" -c 'import os, sys
pid = os.fork()
if pid == 0:
    os.execvp(sys.argv[2], sys.argv[2:])
_, status, usage = os.wait4(pid, 0)
with open(sys.argv[1], "w") as f:
    f.write(f"{usage.ru_maxrss}\n")
sys.exit(os.waitstatus_to_exitcode(status))' "$@"
}

# put FILE TEXT: writes TEXT (printf's format) to FILE in place, as an editor that writes through the file does
put() {
  # shellcheck disable=SC2059
  printf "$2" > "$1"
}

fsize() { if [ -f "$1" ]; then stat -c %s -- "$1"; else echo 0; fi; }

# rkey DIR: the key of the link record of the workspace whose root is DIR
rkey() { printf '%s' "$(realpath "$1")" | sha256sum | cut -c1-32; }

# latest_stamp FILE DIR: `<f> <k>` of DIR's latest stamp line in the stamps file FILE (the largest `f`), or `none`
latest_stamp() {
  local out
  out=$(jq -r -s --arg d "$2" '[.[1:][] | select(.dir? == $d)]
    | if length == 0 then "none" else (max_by(.f) | "\(.f) \(.k)") end' "$1" 2>/dev/null) || out=none
  printf '%s\n' "$out"
}
