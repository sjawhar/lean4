#!/usr/bin/env bash
source ../common.sh
source ../resident-lib.sh

./clean.sh

# The resident process and Lake's check sandbox (S11 and D3): the process serves only a client whose first frame carries
# the cookie (`noCookie`, `wrongCookie`); Lake turns the process off in the sandbox of `lake check` and
# `lake comparator`, where each sandboxed `lake build` gets one line, from the process outside (`checkSandbox`,
# `fakeBwrap`); with `--inadvisably-no-sandbox` the build runs with the process on (`noSandbox`); a LAKE_RESIDENT_DIR
# outside the paths the sandbox covers turns the process off (`dirCovered`), and so does such a LAKE_RESIDENT_POD_DIR
# (`podDirCovered`); each sandbox launch mounts a tmpfs over the fixed root of the secrets after every other mount
# (`secretHidden`); with both selectable directories elsewhere, the process's secret is a 0600 file of the fixed 0700
# root, and no other file holds it (`secretStore`).

# The process, its record and the sandbox are Linux's
if [ "$UNAME" != Linux ]; then
  echo "Skipping test: the resident Lake process and Lake's check sandbox need Linux"
  exit 0
fi

resident_setup
HERE=$PWD
PYTHON=${PYTHON:-python3}
# The run may set its own values (c-suites sets LAKE_RESIDENT_POD_MAX=24 and its LAKE_RESIDENT_IDLE): fix them for this
# test's own directory
export LAKE_RESIDENT_POD_MAX=1 LAKE_RESIDENT_IDLE=1800

copy_to_work probe comparator check
WORK=$(pwd -P)
cp -r comparator nosandbox
# A sandboxed `lake` gets no LAKE_RESIDENT_DIR and no XDG_RUNTIME_DIR: where Lake failed to turn its process off, it
# would use this directory
DEFAULT_DIR=/tmp/lake-resident-$(id -u)

UNCOVERED= LINKDIR=
sandbox_cleanup() {
  local rc=$? f
  set +e
  # Stop each process that a sandboxed `lake` started in the default directory for this test's workspaces
  for f in "$DEFAULT_DIR"/*.json; do
    [ -f "$f" ] || continue
    case "$(jq -r '.workspace // empty' "$f" 2>/dev/null)" in
      "$WORK"/*) resident_signal KILL "$(jq -r '.pid' "$f")" "$(jq -r '.startTime' "$f")" ;;
    esac
  done
  if [ -n "$UNCOVERED" ]; then rm -rf "$UNCOVERED"; fi
  if [ -n "$LINKDIR" ]; then rm -rf "$LINKDIR"; fi
  (exit $rc)
  resident_cleanup
}
trap sandbox_cleanup EXIT

# --- Helpers ---

# on: whether the run has the process on (each assertion about a live process runs only then)
on() { [ "$RESIDENT_OFF" = 0 ]; }

now_ms() { date +%s%3N; }

# record_of PID: the record in the test's directory whose `pid` is PID; fails (prints nothing) where none is
record_of() {
  local f
  for f in "$LAKE_RESIDENT_DIR"/*.json; do
    [ -f "$f" ] || continue
    if [ "$(jq -r '.pid' "$f" 2>/dev/null)" = "$1" ]; then echo "$f"; return 0; fi
  done
  return 1
}

# records: the record files of the test's directory, one per line
records() { (cd "$LAKE_RESIDENT_DIR" && ls -- *.json 2>/dev/null) || true; }

# wait_state FILE STATE: wait up to 10 s until record FILE has `state` STATE
wait_state() {
  local i
  for i in $(seq 100); do
    [ "$(jq -r '.state' "$1" 2>/dev/null)" = "$2" ] && return 0
    sleep 0.1
  done
  return 1
}

# stat_field PID N: field N of /proc/PID/stat (fields after the command's closing parenthesis, which may hold spaces)
stat_field() { sed 's/.*) //' "/proc/$1/stat" | awk -v n="$2" '{ print $(n - 2) }'; }

# show: print the last build's output and line
show() {
  echo "--- output of client $RB_PID (exit $RB_EXIT)"; cat "$RB_OUT"
  echo "--- line of client $RB_PID: $(rline "$RB_PID")"
}

# sel FILE FILTER [JQ ARGS]: the end lines of the JSON lines file FILE that pass FILTER (none where FILE does not
# exist); start lines (`phase: "start"`) are left out
sel() {
  local file=$1 filter=$2
  shift 2
  if [ -f "$file" ]; then jq -c "$@" "select(.phase != \"start\" and ($filter))" "$file"; fi
}

# count FILE FILTER [JQ ARGS]: how many lines of FILE pass FILTER
count() { sel "$@" | wc -l; }

# no_marker: wait 3 s; marker.txt (written by the target `marker`) stays absent
no_marker() {
  local i
  for i in $(seq 30); do
    [ ! -e marker.txt ] || fail "a build ran: marker.txt exists"
    sleep 0.1
  done
}

# uncovered_base: a writable directory whose real path lies under none of /home, /root, /run/user and /tmp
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

# make_launcher DIR: DIR/launcher.sh, a sandbox launcher for COMPARATOR_BWRAP that records each launch in DIR by its
# pid (which is the sandboxed command's: each step execs the next): its arguments (`<pid>.args`, NUL-separated), and
# the environment the command gets (`<pid>.env`, as /proc/<pid>/environ holds it); it runs ../fake-bwrap.sh, since user
# namespaces cannot be assumed in CI containers, with DIR/recorder.sh before the command
make_launcher() {
  mkdir -p "$1"
  cat > "$1/recorder.sh" <<EOF
#!/bin/sh
# Records the environment that the sandboxed command gets, then runs it in this process.
/bin/cat /proc/self/environ > "$1/\$\$.env"
exec "\$@"
EOF
  cat > "$1/launcher.sh" <<EOF
#!/usr/bin/env bash
# Records its arguments, then runs the fake bwrap with the recorder before the command (after the first \`--\`).
printf '%s\0' "\$@" > "$1/\$\$.args"
args=()
inserted=0
for a in "\$@"; do
  args+=("\$a")
  if [ "\$inserted" = 0 ] && [ "\$a" = -- ]; then args+=("$1/recorder.sh"); inserted=1; fi
done
exec "$HERE/../fake-bwrap.sh" "\${args[@]}"
EOF
  chmod +x "$1/recorder.sh" "$1/launcher.sh"
}

# check_launches DIR CPID WS T0 T1: each `lake` that the launcher of DIR ran got LAKE_RESIDENT=0 and
# LAKE_RESIDENT_SANDBOX=1 and no LAKE_RESIDENT_LOG in its environment, and no line names it as its client, in the log
# or in the default directory's; each `lake build` among them has exactly one line, which `lake check` or
# `lake comparator` (CPID) wrote outside the sandbox: `handled: local`, `reason: sandbox` (also with the process off),
# the launch's pid as `builderPid`, its arguments, WS as its workspace; CPID wrote no other line. Sets NBUILDS to the
# number of `lake build` launches.
check_launches() {
  local dir=$1 cpid=$2 ws=$3 t0=$4 t1=$5 f pid i cmd envs lines args nlake=0 a=()
  NBUILDS=0
  for f in "$dir"/*.args; do
    [ -f "$f" ] || continue
    pid=$(basename "$f" .args)
    mapfile -d '' -t a < "$f"
    i=0
    while [ "$i" -lt ${#a[@]} ] && [ "${a[$i]}" != -- ]; do i=$((i + 1)); done
    cmd=${a[$((i + 1))]:-}
    case "${cmd##*/}" in lake|lake.exe) ;; *) continue ;; esac
    nlake=$((nlake + 1))
    echo "launch $pid: ${a[*]:$((i + 1))}"
    test -f "$dir/$pid.env" || fail "launch $pid recorded no environment"
    envs=$(tr '\0' '\n' < "$dir/$pid.env")
    grep -qx 'LAKE_RESIDENT=0' <<<"$envs" || fail "launch $pid: its environment has no LAKE_RESIDENT=0"
    grep -qx 'LAKE_RESIDENT_SANDBOX=1' <<<"$envs" || fail "launch $pid: its environment has no LAKE_RESIDENT_SANDBOX=1"
    ! grep -q '^LAKE_RESIDENT_LOG=' <<<"$envs" || fail "launch $pid: its environment has LAKE_RESIDENT_LOG"
    test_exp "$(count "$RLOG" '.clientPid == $b' --argjson b "$pid")" = 0
    test_exp "$(count "$DEFAULT_DIR/clients.log" '.clientPid == $b' --argjson b "$pid")" = 0
    [ "${a[$((i + 2))]:-}" = build ] || continue
    NBUILDS=$((NBUILDS + 1))
    lines=$(sel "$RLOG" '.clientPid == $c and .builderPid == $b' --argjson c "$cpid" --argjson b "$pid")
    echo "its line: $lines"
    test_exp "$(grep -c . <<<"$lines" || true)" = 1
    args=$(printf '%s\0' "${a[@]:$((i + 2))}" | jq -Rsc 'split("\u0000") | .[:-1]')
    jq -e --arg ws "$ws" --argjson args "$args" --argjson t0 "$t0" --argjson t1 "$t1" '
      .handled == "local" and .reason == "sandbox" and .workspace == $ws and .args == $args and .exit == 0
      and .newProcess == false and .keptModules == 0 and (.reloaded | type) == "boolean"
      and (.at | type) == "number" and .at >= $t0 - 1000 and .at <= $t1 + 1000
      and (.ms | type) == "number" and .ms >= 0 and .ms <= $t1 - $t0 + 1000' <<<"$lines" >/dev/null ||
      fail "launch $pid: its line lacks a field or has a wrong value"
  done
  test_exp "$nlake" -ge 1
  test_exp "$(count "$RLOG" '.clientPid == $c' --argjson c "$cpid")" = "$NBUILDS"
}

# default_clean: no record in the default directory names a workspace of this test
default_clean() {
  local f
  for f in "$DEFAULT_DIR"/*.json; do
    [ -f "$f" ] || continue
    case "$(jq -r '.workspace // empty' "$f" 2>/dev/null)" in
      "$WORK"/*) fail "a process for $(jq -r '.workspace' "$f") started in the default directory $DEFAULT_DIR" ;;
    esac
  done
}

# --- noCookie, wrongCookie ---

if on; then
  echo "# the probed process: the first build of the workspace probe"
  cd "$WORK/probe"
  pws=$(pwd -P)
  rbuild -- Probe; show
  test_exp "$RB_EXIT" = 0
  expect_resident "$RB_PID"
  p=$(builder_of "$RB_PID")
  rec=$(record_of "$p") || fail "no record names the builder $p"
  wait_state "$rec" idle || fail "the record is not idle after the build: $(cat "$rec")"
  port=$(jq -r '.port' "$rec")
  key=$(jq -r '.keyHash' "$rec")
  test_exp "$(jq -r '.workspace' "$rec")" = "$pws"
  cookie_file=$(resident_secret "$(jq -r '.id' "$rec")")
  cookie=$(cat "$cookie_file")
  # The cookie is in no argument and in no environment variable of the process or of the shell that started it
  for q in "$p" "$(stat_field "$p" 4)"; do
    ! grep -qaF "$cookie" "/proc/$q/cmdline" "/proc/$q/environ" 2>/dev/null ||
      fail "the cookie is in the arguments or the environment of process $q"
  done
  # The environment of a `lake build` that this shell starts, for the probe's build frames
  cat /proc/self/environ > "$WORK/probe.env"
  rm -f marker.txt

  echo "# noCookie: a first frame without the cookie: the process closes the connection with no answer and builds nothing"
  test_cmd "$PYTHON" "$HERE/frame_probe.py" none "$port" "$pws" "$key" "$cookie_file" "$WORK/probe.env"
  no_marker
  kill -0 "$p" 2>/dev/null || fail "the process $p ended"

  echo "# wrongCookie: a first frame with a wrong cookie: the process closes the connection with no answer and builds nothing"
  test_cmd "$PYTHON" "$HERE/frame_probe.py" wrong "$port" "$pws" "$key" "$cookie_file" "$WORK/probe.env"
  no_marker
  kill -0 "$p" 2>/dev/null || fail "the process $p ended"

  echo "# the probe's control: the same requests with the cookie build the marker, so only the cookie kept them out"
  test_cmd "$PYTHON" "$HERE/frame_probe.py" right "$port" "$pws" "$key" "$cookie_file" "$WORK/probe.env"
  test -f marker.txt || fail "the request with the cookie built no marker"
  rm -f marker.txt

  echo "# the process still serves its clients"
  rbuild -- marker; show
  test_exp "$RB_EXIT" = 0
  expect_resident "$RB_PID"
  test_exp "$(builder_of "$RB_PID")" = "$p"
  test_exp "$(rfield "$RB_PID" newProcess)" = false
  test -f marker.txt || fail "the build of marker wrote no marker"
fi

# --- checkSandbox ---

echo "# checkSandbox: \`lake comparator\`'s sandboxed lakes run with the process off; each lake build has one line, reason sandbox"
cd "$WORK/comparator"
cws=$(pwd -P)
"$LAKE" resolve-deps
make_launcher "$WORK/launch.comparator"
t0=$(now_ms)
COMPARATOR_BWRAP="$WORK/launch.comparator/launcher.sh" "$LAKE" comparator --config config.json \
  > "$WORK/comparator.out" 2>&1 &
cpid=$!
rwait "$cpid"
t1=$(now_ms)
cat "$WORK/comparator.out"
test_exp "$RB_EXIT" = 0
match_text 'Your solution is okay!' "$WORK/comparator.out"
check_launches "$WORK/launch.comparator" "$cpid" "$cws" "$t0" "$t1"
test_exp "$NBUILDS" -ge 1
default_clean

echo "# checkSandbox: \`lake check\`'s sandboxed lakes run with the process off; one line for each lake build it launches"
cd "$WORK/check"
chws=$(pwd -P)
"$LAKE" resolve-deps
make_launcher "$WORK/launch.check"
t0=$(now_ms)
COMPARATOR_BWRAP="$WORK/launch.check/launcher.sh" "$LAKE" check > "$WORK/check.out" 2>&1 &
cpid=$!
rwait "$cpid"
t1=$(now_ms)
cat "$WORK/check.out"
test_exp "$RB_EXIT" = 0
match_text 'Lean default kernel accepts the solution' "$WORK/check.out"
check_launches "$WORK/launch.check" "$cpid" "$chws" "$t0" "$t1"
default_clean

# --- fakeBwrap ---

echo "# fakeBwrap: under ../fake-bwrap.sh (no isolation): one sandbox line for each launch of lake build, none from inside"
cd "$WORK/comparator"
t0=$(now_ms)
COMPARATOR_BWRAP="$HERE/../fake-bwrap.sh" "$LAKE" comparator --config config.json > "$WORK/fake.out" 2>&1 &
cpid=$!
rwait "$cpid"
t1=$(now_ms)
cat "$WORK/fake.out"
test_exp "$RB_EXIT" = 0
match_text 'Your solution is okay!' "$WORK/fake.out"
launches=$(grep -cE 'UNSAFELY RUNNING exec ([^ ]*/)?lake build( |$)' "$WORK/fake.out" || true)
test_exp "$launches" -ge 1
lines=$(sel "$RLOG" '.clientPid == $c' --argjson c "$cpid")
echo "--- lines of lake comparator $cpid:"; echo "$lines"
test_exp "$(grep -c . <<<"$lines" || true)" = "$launches"
# The outer line says `sandbox` also with the process off (the architect's decision: sandbox takes precedence over off)
while IFS= read -r l; do
  jq -e --argjson c "$cpid" --arg ws "$cws" '
    .handled == "local" and .reason == "sandbox" and .workspace == $ws and .args[0] == "build" and .exit == 0
    and (.builderPid | type) == "number" and .builderPid != $c' <<<"$l" >/dev/null ||
    fail "lake comparator $cpid: a line has a wrong value: $l"
done <<<"$lines"
test_exp "$(jq -r '.builderPid' <<<"$lines" | sort -u | wc -l)" = "$launches"
# No line from inside the sandbox: every line of this workspace since the start is lake comparator's, in the log and in
# the default directory's
test_exp "$(count "$RLOG" '.workspace == $w and .at >= $t0 and .clientPid != $c' \
  --arg w "$cws" --argjson t0 "$t0" --argjson c "$cpid")" = 0
test_exp "$(count "$DEFAULT_DIR/clients.log" '.workspace == $w and .at >= $t0' --arg w "$cws" --argjson t0 "$t0")" = 0
default_clean

# --- secretHidden ---

echo "# secretHidden: each sandbox launch mounts a tmpfs over the secrets' root after every other mount, so no bind shows it"
cd "$WORK/comparator"
MOUNT_DIR=$(mktemp -d "$WORK/bwrap-mounts.XXXXXX")
# Lake starts the sandbox with an empty environment: builtins and absolute paths only. One mount log per launch.
cat > "$WORK/record-bwrap.sh" <<EOF
#!/bin/bash
exec /usr/bin/env FAKE_BWRAP_MOUNT_LOG="$MOUNT_DIR/mounts.\$\$" "$HERE/../fake-bwrap.sh" "\$@"
EOF
chmod +x "$WORK/record-bwrap.sh"
COMPARATOR_BWRAP="$WORK/record-bwrap.sh" "$LAKE" comparator --config config.json > "$WORK/secret.out" 2>&1 &
rwait "$!"
cat "$WORK/secret.out"
test_exp "$RB_EXIT" = 0
secret_mount="--tmpfs $(resident_secret_root)"
nmounts=0
for f in "$MOUNT_DIR"/mounts.*; do
  [ -f "$f" ] || continue
  nmounts=$((nmounts + 1))
  echo "--- mounts of launch ${f##*.}:"; cat "$f"
  test_exp "$(grep -cxF -- "$secret_mount" "$f")" = 1
  test_exp "$(tail -n 1 "$f")" = "$secret_mount"
done
test_exp "$nmounts" -ge 1
default_clean

# --- noSandbox ---

echo "# noSandbox: with --inadvisably-no-sandbox, lake build runs with the process on, and no line says sandbox"
cd "$WORK/nosandbox"
nws=$(pwd -P)
"$LAKE" resolve-deps
t0=$(now_ms)
COMPARATOR_BWRAP=lake-comparator-no-such-sandbox "$LAKE" comparator --config config.json --inadvisably-no-sandbox \
  > "$WORK/nosandbox.out" 2>&1 &
cpid=$!
rwait "$cpid"
t1=$(now_ms)
cat "$WORK/nosandbox.out"
test_exp "$RB_EXIT" = 0
match_text 'Your solution is okay!' "$WORK/nosandbox.out"
match_text 'WARNING: Sandbox disabled' "$WORK/nosandbox.out"
# The workspace is this case's own. As in residentLog, a line counts from 1 s before t0: the Challenge
# client's `at` has read up to 0.5 s before t0, with the process on and with it off.
lines=$(sel "$RLOG" '.workspace == $w and .at >= $t0 - 1000' --arg w "$nws" --argjson t0 "$t0")
echo "--- lines of the workspace $nws (t0 $t0, t1 $t1):"; echo "$lines"
test_exp "$(jq -c '.args' <<<"$lines" | sort | tr -d '\n')" = '["build","Challenge"]["build","Solution"]'
test_exp "$(jq -c 'select(.reason == "sandbox")' <<<"$lines" | wc -l)" = 0
test_exp "$(count "$RLOG" '.clientPid == $c' --argjson c "$cpid")" = 0
for client in $(jq -r '.clientPid' <<<"$lines"); do
  test_exp "$client" != "$cpid"
  expect_resident "$client"
done
if on; then
  test_exp "$(jq -r '.builderPid' <<<"$lines" | sort -u | wc -l)" = 1
  nb=$(jq -r '.builderPid' <<<"$lines" | head -n 1)
  rec=$(record_of "$nb") || fail "no record names the builder $nb"
  test_exp "$(jq -r '.workspace' "$rec")" = "$nws"
fi

# --- dirCovered ---

echo "# dirCovered: a LAKE_RESIDENT_DIR whose real path lies outside /home, /root, /run/user and /tmp turns the process off"
cd "$WORK/probe"
base=$(uncovered_base) || fail "no writable directory outside /home, /root, /run/user and /tmp (tried /var/tmp, /dev/shm)"
UNCOVERED=$(mktemp -d "$base/lake-resident-uncovered.XXXXXX")
resident_track_dir "$UNCOVERED"
before=$(records)
rbuild "LAKE_RESIDENT_DIR=$UNCOVERED" -- Probe; show
test_exp "$RB_EXIT" = 0
expect_local "$RB_PID" dir-not-covered
test_exp "$(builder_of "$RB_PID")" = "$RB_PID"
if ls "$UNCOVERED"/*.json >/dev/null 2>&1; then fail "a record exists in $UNCOVERED"; fi

echo "# dirCovered: the same directory through a link under /tmp: its real path decides"
LINKDIR=$(mktemp -d /tmp/lake-resident-link.XXXXXX)
ln -s "$UNCOVERED" "$LINKDIR/dir"
rbuild "LAKE_RESIDENT_DIR=$LINKDIR/dir" -- Probe; show
test_exp "$RB_EXIT" = 0
expect_local "$RB_PID" dir-not-covered
if ls "$UNCOVERED"/*.json >/dev/null 2>&1; then fail "a record exists in $UNCOVERED"; fi
test_exp "$(records)" = "$before"

echo "# dirCovered: the test's own directory, under /tmp, is covered"
rbuild -- Probe; show
test_exp "$RB_EXIT" = 0
expect_resident "$RB_PID"

# --- podDirCovered ---

echo "# podDirCovered: a LAKE_RESIDENT_POD_DIR whose real path lies outside /home, /root, /run/user and /tmp turns the process off"
UNCOVERED_POD=$(mktemp -d "$base/lake-resident-uncovered-pod.XXXXXX")
resident_track_pod_dir "$UNCOVERED_POD"
before=$(records)
rbuild "LAKE_RESIDENT_POD_DIR=$UNCOVERED_POD" -- Probe; show
test_exp "$RB_EXIT" = 0
expect_local "$RB_PID" dir-not-covered
test_exp "$(builder_of "$RB_PID")" = "$RB_PID"
# The client touched neither a pod.lock nor a registry there
test_exp -z "$(ls -A "$UNCOVERED_POD")"
test_exp "$(records)" = "$before"

echo "# podDirCovered: the same directory through a link under /tmp: its real path decides"
ln -s "$UNCOVERED_POD" "$LINKDIR/pod"
rbuild "LAKE_RESIDENT_POD_DIR=$LINKDIR/pod" -- Probe; show
test_exp "$RB_EXIT" = 0
expect_local "$RB_PID" dir-not-covered
test_exp -z "$(ls -A "$UNCOVERED_POD")"
test_exp "$(records)" = "$before"

# --- secretStore ---

echo "# secretStore: with both selectable directories elsewhere, the secret is a 0600 file of the fixed 0700 root, and no other file holds it"
resident_new_dir SS_DIR
resident_new_pod_dir SS_POD
resident_new_dir SS_XDG
cp -r "$HERE/probe" "$WORK/secret"
chmod -R u+w "$WORK/secret"
cd "$WORK/secret"
rbuild "LAKE_RESIDENT_DIR=$SS_DIR" "LAKE_RESIDENT_POD_DIR=$SS_POD" "XDG_RUNTIME_DIR=$SS_XDG" -- Probe; show
test_exp "$RB_EXIT" = 0
expect_resident "$RB_PID"
if on; then
  sp=$(builder_of "$RB_PID")
  sid=$(resident_id_of "$sp" "$SS_DIR") || fail "no record in $SS_DIR names the builder $sp"
  sf=$(resident_secret "$sid")
  root=$(resident_secret_root)
  test_exp "$root" = "/tmp/lake-resident-$(id -u)/secrets"
  [ -f "$sf" ] && [ ! -L "$sf" ] || fail "no secret file $sf"
  test_exp "$(stat -c '%a %u' "$sf")" = "600 $(id -u)"
  [ -d "$root" ] && [ ! -L "$root" ] || fail "the secret root $root is not a directory"
  test_exp "$(stat -c '%a %u' "$root")" = "700 $(id -u)"
  grep -qxE '[0-9a-f]{64}' "$sf" || fail "the secret of process $sid is not 64 lower-case hex characters"
  # Neither selectable directory, nor XDG_RUNTIME_DIR, the workspace or the client log holds it (`grep -f` reads it from
  # its file, so the secret is in no argument and is never printed)
  if grep -rqF -f "$sf" "$SS_DIR" "$SS_POD" "$SS_XDG" "$WORK/secret" "$RLOG" 2>/dev/null; then
    fail "the secret of process $sid is in a file outside the fixed root"
  fi
  # In the uid's default directory, the process's own file in the fixed root alone holds it
  holders=$(grep -rlF -f "$sf" "$(resident_default_root)" 2>/dev/null || true)
  test_exp "$holders" = "$sf"
  pod_entry_ok "$SS_POD" "$sid" "$SS_DIR"
fi

resident_end
