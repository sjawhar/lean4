#!/usr/bin/env bash
source ../common.sh
source ../resident-lib.sh

./clean.sh

# The resident Lake process: its start, its later builds, the descriptors it does not inherit, the exits a build calls,
# the client's directory, what a build and a workspace load write to the process's descriptors 1 and 2, and the write
# of a new process's cookie. The cases: `first` (the client reserves and admits the process under the pod directory's
# `pod.lock`, `$LAKE_RESIDENT_POD_DIR/pod.lock`, and its pod entry locates its record), `second`, `noWaitAfterExit`,
# `pipes`, `lowFds`, `exitCodes`, `subdirTarget`, `fdLoad`, `fdWrites`, `fdExit` and `cookieLink`.

# The process, its record and its descriptors are read from Linux's /proc
if [ "$UNAME" != Linux ]; then
  echo "Skipping test: the resident Lake process is read through Linux's /proc"
  exit 0
fi

resident_setup
PYTHON=${PYTHON:-python3}
# The run may set its own values (a suite may set LAKE_RESIDENT_POD_MAX=24 and its LAKE_RESIDENT_IDLE): fix them for
# this test's own directory. Two processes, so that a reference build in a copy of the tree does not stop the first one.
export LAKE_RESIDENT_POD_MAX=2 LAKE_RESIDENT_IDLE=1800

# --- Helpers ---

# sbuild [NAME=VALUE ...] -- ARGS: as `rbuild`, with stdout in RB_STDOUT and stderr in RB_STDERR, two files
sbuild() {
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  RB_STDOUT=$(mktemp "$RBUILDS/stdout.XXXXXX")
  RB_STDERR=$(mktemp "$RBUILDS/stderr.XXXXXX")
  echo '$' ${envs[@]+"${envs[@]}"} lake build "$@"
  if [ ${#envs[@]} -gt 0 ]; then
    env "${envs[@]}" "$LAKE" build "$@" >"$RB_STDOUT" 2>"$RB_STDERR" &
  else
    "$LAKE" build "$@" >"$RB_STDOUT" 2>"$RB_STDERR" &
  fi
  RB_PID=$!
  rwait "$RB_PID"
  echo "--- stdout of client $RB_PID (exit $RB_EXIT)"; cat "$RB_STDOUT"
  echo "--- stderr of client $RB_PID"; cat "$RB_STDERR"
  echo "--- line of client $RB_PID: $(rline "$RB_PID")"
}

# fd_links PID: the target of each descriptor of process PID, one per line
fd_links() {
  local f
  for f in /proc/"$1"/fd/*; do readlink "$f" 2>/dev/null || true; done
}

# inherited_fds: from lines `<n> <flags>` on stdin (the fixtures' shape: the `flags` of /proc/<pid>/fdinfo/<n> in
# octal, empty where the entry had no fdinfo), the descriptors above 2 that lack O_CLOEXEC (0o2000000), which a
# child inherits
inherited_fds() {
  "$PYTHON" -c 'import sys
fds = []
for line in sys.stdin:
    p = line.split()
    if len(p) == 2 and int(p[0]) > 2 and not int(p[1], 8) & 0o2000000:
        fds.append(int(p[0]))
print(" ".join(map(str, sorted(fds))))'
}

# fd_flags: the same lines for the process that runs it, so for the descriptors that a child of the caller inherits
# (Python opens its own descriptors with O_CLOEXEC)
fd_flags() {
  "$PYTHON" -c 'import os
for n in sorted(os.listdir("/proc/self/fd"), key=int):
    try:
        with open(f"/proc/self/fdinfo/{n}") as f:
            flags = next(l.split()[1] for l in f if l.startswith("flags:"))
    except (OSError, StopIteration):
        flags = ""
    print(n, flags)'
}

# norm FILE FROM TO: FILE with each FROM replaced by TO, each job time such as `(1.2s)` or `(30ms)` by `(T)`, and each
# job's position `[2/8]` by `[_/8]`, its lines sorted: jobs that run at once finish in any order, in either build
norm() {
  sed -E -e 's/\([0-9.]+m?s\)/(T)/g' -e 's/\[[0-9]+\/([0-9]+)\]/[_\/\1]/g' "$1" | awk -v a="$2" -v b="$3" '{
    out = ""; s = $0
    while ((i = index(s, a)) > 0) { out = out substr(s, 1, i - 1) b; s = substr(s, i + length(a)) }
    print out s }' | LC_ALL=C sort
}

# seta N: `Basic/A.lean` defines `a` as N, so the next build compiles it again
seta() {
  printf 'module\n\n/-! A module that `residentBasic` edits, so that a build must compile it again. -/\n\npublic section\n\ndef a : Nat := %s\n' "$1" > Basic/A.lean
}

# fd_lines: the last build (`sbuild`) printed the line OUT-LINE once, on stdout alone, and ERR-LINE once, on stderr
# alone, as the targets of the package `fdout` write them
fd_lines() {
  test_cmd_eq 1 grep -cx OUT-LINE "$RB_STDOUT"
  test_cmd_eq 1 grep -cx ERR-LINE "$RB_STDERR"
  no_match_text ERR-LINE "$RB_STDOUT"
  no_match_text OUT-LINE "$RB_STDERR"
}

# fd_null: with the process on, descriptors 1 and 2 of the process that ran client RB_PID's build are null again
fd_null() {
  local p n
  resident_on || return 0
  p=$(builder_of "$RB_PID")
  for n in 1 2; do test_exp "$(readlink "/proc/$p/fd/$n")" = /dev/null; done
}

# --- The fixtures: the helpers above parse what Linux gives, before they check this test's own setup. Each fixture is
# the output of `sh -c 'for n in $(ls /proc/$$/fd); do printf "%s " "$n"; sed -n "s/^flags:[[:space:]]*//p"
# /proc/$$/fdinfo/$n; done'` (`plain`), and of the same loop after `exec 12> <file>; exec 3< /dev/null` in bash
# (`null3-file12`), in a gVisor pod (`gvisor`) and in a runc CI Job (`runc`) ---

echo "# fixtures: the descriptors that a child inherits, from /proc/<pid>/fdinfo"
for rt in gvisor runc; do
  for fx in plain null3-file12; do
    test -f "fixtures/fdinfo-$fx-$rt.txt" || fail "missing fixture fixtures/fdinfo-$fx-$rt.txt"
  done
  # A child of an agent's shell inherits 0 to 2 only
  test_exp "$(inherited_fds < "fixtures/fdinfo-plain-$rt.txt")" = ""
  # `exec 12> <file>; exec 3< /dev/null`: a child inherits 3 and 12 (the loop's own entry has no fdinfo)
  test_exp "$(inherited_fds < "fixtures/fdinfo-null3-file12-$rt.txt")" = "3 12"
done

# The cases set the caller's descriptors themselves (`pipes`, `lowFds`): close each one above 2 that this script
# inherited, so that its builds start, as in the `plain` fixtures, with 0 to 2 only.
for n in $(fd_flags | inherited_fds); do
  echo "closing inherited descriptor $n"
  eval "exec $n>&-"
done

copy_to_work basic
WORK=$(pwd -P)
cd basic
WS=$(pwd -P)

# --- first ---

echo "# first: the first build reserves and admits one process under the pod directory's pod.lock; it stays after its client exits"
t0=$(now_ms)
sbuild --
test_exp "$RB_EXIT" = 0
match_text "Build completed successfully" "$RB_STDOUT"
expect_resident "$RB_PID"
B1=$(builder_of "$RB_PID")
if resident_on; then
  test_exp "$(rfield "$RB_PID" newProcess)" = true
  test_exp "$B1" != "$RB_PID"
  kill -0 "$B1" 2>/dev/null || fail "the resident process $B1 ended with its first client"
  test_exp "$(resident_pids | wc -l)" = 1
  test -f "$LAKE_RESIDENT_POD_DIR/pod.lock" || fail "no pod.lock in the pod directory $LAKE_RESIDENT_POD_DIR"
  test ! -e "$LAKE_RESIDENT_DIR/pod.lock" || fail "a pod.lock in the private directory $LAKE_RESIDENT_DIR"
  id=$(resident_id_of "$B1") || fail "no record in $LAKE_RESIDENT_DIR names the builder $B1"
  rec=$LAKE_RESIDENT_DIR/$id.json
  wait_rec_state "$rec" idle 10 || fail "the record is not idle after the build: $(cat "$rec")"
  # The record gets each Lake build file's SHA-256 once the process has computed them, after its first build
  poll 60 jq -e 'all(.lakeBuild[]; has("sha256"))' "$rec" >/dev/null ||
    fail "the record has no SHA-256 of its Lake build within 60 s: $(cat "$rec")"
  cat "$rec"
  [[ $id =~ ^[0-9a-f]{32}$ ]] || fail "the record's name $id is not 32 lower-case hex characters"
  # The pod entry of the admitted process locates this record and holds no secret
  pod_entry_ok "$LAKE_RESIDENT_POD_DIR" "$id" "$LAKE_RESIDENT_DIR"
  test_exp "$(pod_phase "$LAKE_RESIDENT_POD_DIR/pod/$id.json")" = admitted
  exe=$(readlink "/proc/$B1/exe")
  jq -e --arg id "$id" --argjson pid "$B1" --arg st "$(proc_start_time "$B1")" --arg ws "$WS" --arg exe "$exe" \
    --argjson ino "$(stat -L -c %i "$exe")" --argjson size "$(stat -L -c %s "$exe")" \
    --arg sha "$(sha256sum "$exe" | cut -d' ' -f1)" '
    .format == 1 and .id == $id and .pid == $pid and (.startTime | tostring) == $st and .workspace == $ws
    and (.keyHash | type) == "string" and (.keyHash | length) > 0
    and (.lakeBuild | type) == "array"
    and all(.lakeBuild[]; (.path | type) == "string" and (.dev | type) == "number" and (.ino | type) == "number"
      and (.size | type) == "number" and (.mtime | type) == "number" and (.ctime | type) == "number"
      and (.sha256 | test("^[0-9a-f]{64}$")))
    and any(.lakeBuild[]; .path == $exe and .ino == $ino and .size == $size and .sha256 == $sha)
    and (.port | type) == "number" and .port > 0 and .port < 65536
    and .state == "idle" and (.idleSince | type) == "number" and (.startedAt | type) == "number"
    and (.memory | type) == "object"' "$rec" >/dev/null || fail "the record lacks a field or has a wrong value"
  cookie=$(resident_secret "$(jq -r '.id' "$rec")")
  test -f "$cookie" || fail "no secret file $cookie"
  test_exp "$(stat -c %a "$cookie")" = 600
  test_exp "$(stat -c %a "$(resident_secret_root)")" = 700
  [[ $(cat "$cookie") =~ ^[0-9a-f]{64}$ ]] || fail "the secret is not 64 hex characters"
  # LAKE_RESIDENT_DIR and LAKE_RESIDENT_POD_DIR hold no secret
  if grep -rlqF "$(cat "$cookie")" "$LAKE_RESIDENT_DIR" "$LAKE_RESIDENT_POD_DIR" 2>/dev/null; then
    fail "the secret is in a file of LAKE_RESIDENT_DIR or LAKE_RESIDENT_POD_DIR"
  fi
  test -f "${rec%.json}.lock" || fail "no lock file ${rec%.json}.lock"
  lock_held "${rec%.json}.lock" || fail "no process holds the lock ${rec%.json}.lock"
else
  test_exp "$B1" = "$RB_PID"
  test_exp "$(rfield "$RB_PID" newProcess)" = false
fi
t1=$(now_ms)
jq -e --argjson t0 "$t0" --argjson t1 "$t1" --arg ws "$WS" '
  .workspace == $ws and .args == ["build"] and .exit == 0 and .at >= $t0 - 1000 and .at <= $t1 + 1000
  and (.ms | type) == "number"' <<<"$(rline "$RB_PID")" >/dev/null || fail "the first build's line"

# --- second ---

echo "# second: the next build of the workspace runs in that process, on the kept workspace, as a fresh Lake prints it"
if resident_on; then
  # The reference: the first build of a new process (LAKE_RESIDENT_POD_MAX=2) in a copy of the tree as it is now
  rm -rf "$WS-ref"
  cp -a "$WS" "$WS-ref"
fi
sbuild --
test_exp "$RB_EXIT" = 0
expect_resident "$RB_PID"
if resident_on; then
  test_exp "$(builder_of "$RB_PID")" = "$B1"
  test_exp "$(rfield "$RB_PID" newProcess)" = false
  second_out=$RB_STDOUT second_err=$RB_STDERR
  cd "$WS-ref"
  sbuild --
  cd "$WS"
  test_exp "$RB_EXIT" = 0
  expect_resident "$RB_PID"
  test_exp "$(rfield "$RB_PID" newProcess)" = true
  ref_b=$(builder_of "$RB_PID")
  test_exp "$ref_b" != "$B1"
  diff -u <(norm "$RB_STDOUT" "$WS-ref" "$WS") <(norm "$second_out" "$WS" "$WS") ||
    fail "the second build's stdout differs from the reference build's"
  diff -u <(norm "$RB_STDERR" "$WS-ref" "$WS") <(norm "$second_err" "$WS" "$WS") ||
    fail "the second build's stderr differs from the reference build's"
  kill -TERM "$ref_b"
  wait_gone "$ref_b" 10
  kill -0 "$B1" 2>/dev/null || fail "the first process $B1 ended"
fi

# --- noWaitAfterExit ---

echo "# noWaitAfterExit: a build that starts as soon as the previous build's client exits prints no waiting line, and what a build after no earlier build prints"
# The reference: the first build of a new process in a copy of the tree as it is now
rm -rf "$WS-ref"
cp -a "$WS" "$WS-ref"
cd "$WS-ref"
sbuild --
cd "$WS"
test_exp "$RB_EXIT" = 0
ref_out=$RB_STDOUT ref_err=$RB_STDERR
if resident_on; then
  test_exp "$(rfield "$RB_PID" newProcess)" = true
  ref_b=$(builder_of "$RB_PID")
  test_exp "$ref_b" != "$B1"
  kill -TERM "$ref_b"
  wait_gone "$ref_b" 10
fi
# The process frees what a build held after the build's `exit` frame, still in that build's turn: the second build of
# each pair starts as soon as the first one's client exits, so it may come during that freeing and then waits for it,
# with no waiting line.
for pair in 1 2 3; do
  d=$(mktemp -d "$RBUILDS/pair.XXXXXX")
  set +e
  "$LAKE" build >"$d/out1" 2>"$d/err1" &
  c1=$!
  wait "$c1"
  e1=$?
  "$LAKE" build >"$d/out2" 2>"$d/err2" &
  c2=$!
  wait "$c2"
  e2=$?
  set -e
  resident_track_scan
  for n in 1 2; do
    echo "--- pair $pair, build $n: stdout"; cat "$d/out$n"
    echo "--- pair $pair, build $n: stderr"; cat "$d/err$n"
  done
  test_exp "$e1" = 0
  test_exp "$e2" = 0
  for c in "$c1" "$c2"; do
    expect_resident "$c"
    if resident_on; then test_exp "$(builder_of "$c")" = "$B1"; fi
  done
  ! grep -qF 'waiting for another Lake process' "$d/out2" "$d/err2" ||
    fail "pair $pair: the build after an ended build printed the waiting line"
  diff -u <(norm "$ref_out" "$WS-ref" "$WS") <(norm "$d/out2" "$WS" "$WS") ||
    fail "pair $pair: the second build's stdout differs from that of a build after no earlier build"
  diff -u <(norm "$ref_err" "$WS-ref" "$WS") <(norm "$d/err2" "$WS" "$WS") ||
    fail "pair $pair: the second build's stderr differs from that of a build after no earlier build"
done

# --- subdirTarget ---

echo "# subdirTarget: the build runs in the client's directory: paths relative to it name the workspace and the module"
seta 4
mkdir -p sub/deeper
cd sub/deeper
sbuild -- -v -d ../.. ../../Basic/A.lean
cd "$WS"
test_exp "$RB_EXIT" = 0
match_text "Built Basic.A" "$RB_STDOUT"
expect_resident "$RB_PID"
jq -e --arg ws "$WS" '.workspace == $ws and .args == ["build", "-v", "-d", "../..", "../../Basic/A.lean"]' \
  <<<"$(rline "$RB_PID")" >/dev/null || fail "the line of the build from a subdirectory"
if resident_on; then
  test_exp "$(builder_of "$RB_PID")" = "$B1"
  test_exp "$(rfield "$RB_PID" newProcess)" = false
fi

# --- exitCodes ---

echo "# exitCodes: --no-build with a build needed ends that build with status 3; the process stays and serves the next"
seta 5
sbuild -- --no-build
test_exp "$RB_EXIT" = 3
expect_resident "$RB_PID"
test_exp "$(rfield "$RB_PID" exit)" = 3
if resident_on; then
  test_exp "$(builder_of "$RB_PID")" = "$B1"
  kill -0 "$B1" 2>/dev/null || fail "the process $B1 ended with the build that called an exit"
fi
sbuild --
test_exp "$RB_EXIT" = 0
expect_resident "$RB_PID"
if resident_on; then test_exp "$(builder_of "$RB_PID")" = "$B1"; fi

echo "# exitCodes: a build that fails only for the build service ends with status 75; the process stays and serves the next"
cp -r "$RESIDENT_TEST_DIR/basic" "$WORK/svc"
chmod -R u+w "$WORK/svc"
cd "$WORK/svc"
svc_env=(
  "LAKE_REMOTE_EXEC_CLIENT=$RESIDENT_TEST_DIR/../remoteExec/fake_lean_remote.py" "FAKE_CAS=$WORK/svc.cas" "FAKE_LOG=$WORK/svc.fake.log"
  "LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000001"
  "LAKE_REMOTE_EXEC_SYSROOT=$(lean --print-prefix)" "LAKE_CACHE_DIR=$WORK/svc.cache"
  FAKE_UNREACHABLE=1 LAKE_REMOTE_EXEC_FALLBACK=fail LAKE_REMOTE_EXEC=grpc://fake:1
)
sbuild "${svc_env[@]}" --
test_exp "$RB_EXIT" = 75
cat "$RB_STDOUT" "$RB_STDERR" > "$WORK/svc.out"
match_text "build service at grpc://fake:1 did not answer" "$WORK/svc.out"
expect_resident "$RB_PID"
test_exp "$(rfield "$RB_PID" exit)" = 75
b_svc=$(builder_of "$RB_PID")
if resident_on; then kill -0 "$b_svc" 2>/dev/null || fail "the process $b_svc ended with the build that called an exit"; fi
sbuild "${svc_env[@]}" --
test_exp "$RB_EXIT" = 75
expect_resident "$RB_PID"
if resident_on; then
  test_exp "$(builder_of "$RB_PID")" = "$b_svc"
  test_exp "$(rfield "$RB_PID" newProcess)" = false
fi

echo "# exitCodes: the elan restart: the build's status is the restarted Lake's, and its output reaches the client"
mkdir -p "$WORK/elan/dep"
printf 'name = "elanroot"\n\n[[require]]\nname = "dep"\npath = "dep"\n' > "$WORK/elan/lakefile.toml"
printf 'name = "dep"\n' > "$WORK/elan/dep/lakefile.toml"
printf 'lean-resident-test\n' > "$WORK/elan/dep/lean-toolchain"
cat > "$WORK/fake-elan.sh" <<'EOF'
#!/bin/sh
# A stand-in for `elan`: prints its arguments on stdout and a line on stderr, then exits 7.
printf 'fake elan: %s\n' "$*"
printf 'fake elan on stderr\n' >&2
exit 7
EOF
chmod +x "$WORK/fake-elan.sh"
cd "$WORK/elan"
# The root has no manifest and no `lean-toolchain`: the build takes `dep`'s toolchain and restarts Lake through Elan
sbuild ELAN_HOME= "ELAN=$WORK/fake-elan.sh" --
test_exp "$RB_EXIT" = 7
match_text "fake elan: run --install lean-resident-test lake build" "$RB_STDOUT"
match_text "fake elan on stderr" "$RB_STDERR"
expect_resident "$RB_PID"
test_exp "$(rfield "$RB_PID" exit)" = 7

# --- fdLoad, fdWrites, fdExit ---

case "$(uname -m)" in
  x86_64 | aarch64 | riscv64) fd_relay=1 ;;
  *) fd_relay=0 ;;
esac
if [ "$fd_relay" = 1 ]; then
  echo "# fdLoad: what a child of the lakefile's elaboration writes to descriptor 2 reaches the client once, on the build that loads the workspace, as a fresh Lake's load writes it; the next build, which loads nothing, writes none of it"
  for d in fdload-fresh fdload-resident; do
    cp -r "$RESIDENT_TEST_DIR/fdload" "$WORK/$d"
    chmod -R u+w "$WORK/$d"
  done
  # The reference: a fresh Lake's load writes the line; its next build reads the lakefile's olean and does not
  cd "$WORK/fdload-fresh"
  sbuild LAKE_RESIDENT=0 -- noop
  test_exp "$RB_EXIT" = 0
  expect_local "$RB_PID" off
  test_cmd_eq 1 grep -cx LOAD-LINE "$RB_STDERR"
  sbuild LAKE_RESIDENT=0 -- noop
  test_exp "$RB_EXIT" = 0
  expect_local "$RB_PID" off
  no_match_text LOAD-LINE "$RB_STDERR"
  cd "$WORK/fdload-resident"
  sbuild LAKE_RESIDENT_POD_MAX=24 -- noop
  test_exp "$RB_EXIT" = 0
  expect_resident "$RB_PID"
  if resident_on; then test_exp "$(rfield "$RB_PID" reloaded)" = true; fi
  test_cmd_eq 1 grep -cx LOAD-LINE "$RB_STDERR"
  sbuild LAKE_RESIDENT_POD_MAX=24 -- noop
  test_exp "$RB_EXIT" = 0
  expect_resident "$RB_PID"
  if resident_on; then test_exp "$(rfield "$RB_PID" reloaded)" = false; fi
  no_match_text LOAD-LINE "$RB_STDERR"

  echo "# fdWrites: the lines that a build's child writes to the process's descriptors 1 and 2 reach the client's stdout and stderr, as those of a fresh Lake's child do; then the process's descriptors are null again"
  cp -r "$RESIDENT_TEST_DIR/fdout" "$WORK/fdout"
  chmod -R u+w "$WORK/fdout"
  cd "$WORK/fdout"
  # The reference: a fresh Lake, whose child writes to the client's own descriptors
  sbuild LAKE_RESIDENT=0 -- fdWrites
  test_exp "$RB_EXIT" = 0
  expect_local "$RB_PID" off
  fd_lines
  # With LAKE_RESIDENT_POD_MAX high the client starts the workspace's process in a free slot: no busy process of the
  # pod can make it build here (`pod-busy`)
  sbuild LAKE_RESIDENT_POD_MAX=24 -- fdWrites
  test_exp "$RB_EXIT" = 0
  expect_resident "$RB_PID"
  fd_lines
  fd_null

  echo "# fdExit: the lines that a build's child writes to descriptors 1 and 2 before the build calls an exit reach the client, with the exit's code, as those of a fresh Lake's child do"
  sbuild LAKE_RESIDENT=0 -- fdExit
  test_exp "$RB_EXIT" = 5
  expect_local "$RB_PID" off
  fd_lines
  sbuild LAKE_RESIDENT_POD_MAX=24 -- fdExit
  test_exp "$RB_EXIT" = 5
  expect_resident "$RB_PID"
  test_exp "$(rfield "$RB_PID" exit)" = 5
  fd_lines
  fd_null
else
  echo "# fdLoad, fdWrites, fdExit: not run on $(uname -m): the resident process relays descriptors 1 and 2 on Linux on x86-64, AArch64 and RISC-V alone"
fi

# --- pipes ---

echo "# pipes: a caller with a pipe on descriptor 3 and a file on 12: the start uses LAKE_PUSH_SHELL, and \$(lake build) returns"
if resident_on; then stop_residents; fi
cd "$WS"
f12=$WORK/fd12.txt pidf=$WORK/client.pid pipef=$WORK/client.pipe cap=$WORK/client.out
push_shell=$WORK/push-shell.sh push_log=$WORK/push-shell.log
cat > "$push_shell" <<EOF
#!/bin/sh
# Records each start that uses LAKE_PUSH_SHELL, then runs bash as that shell.
printf '%s\n' "\$*" >> "$push_log"
exec /bin/bash "\$@"
EOF
chmod +x "$push_shell"
# The caller's setup: a child inherits exactly 3 and 12
test_exp "$( (exec 12>"$f12"; fd_flags 3>&1) | inherited_fds)" = "3 12"
(
  out=$(
    exec 12>"$f12"
    readlink "/proc/$BASHPID/fd/1" > "$pipef"
    LAKE_PUSH_SHELL="$push_shell" "$LAKE" build 3>&1 2>&1 &
    echo $! > "$pidf"
    if wait $!; then echo "exit=0"; else echo "exit=$?"; fi
  )
  printf '%s\n' "$out" > "$cap"
) &
sub=$!
wait_gone "$sub" 120 || fail "\$(lake build) did not return within 120 s: a process still holds its pipe"
wait "$sub" || true
cat "$cap"
grep -qx "exit=0" "$cap" || fail "the build in \$(lake build) failed"
client=$(cat "$pidf")
expect_resident "$client"
if resident_on; then
  test_exp "$(rfield "$client" newProcess)" = true
  p=$(builder_of "$client")
  test -s "$push_log" || fail "the start did not use LAKE_PUSH_SHELL"
  match_text "resident serve --id" "$push_log"
  links=$(fd_links "$p")
  echo "descriptors of $p:"; echo "$links"
  ! grep -qxF "$(cat "$pipef")" <<<"$links" || fail "the process $p holds the caller's pipe"
  ! grep -qxF "$(readlink -f "$f12")" <<<"$links" || fail "the process $p holds the caller's file"
  for n in 0 1 2; do test_exp "$(readlink "/proc/$p/fd/$n")" = /dev/null; done
fi

# --- lowFds ---

echo "# lowFds: a caller with a pipe on descriptor 5 alone and LAKE_PUSH_SHELL missing: the start uses /bin/sh"
if resident_on; then stop_residents; fi
# The caller's setup: a child inherits exactly 5
test_exp "$(fd_flags 5>&1 | inherited_fds)" = "5"
rm -f "$pidf" "$pipef" "$cap"
(
  out=$(
    readlink "/proc/$BASHPID/fd/1" > "$pipef"
    LAKE_PUSH_SHELL=/nonexistent/resident-test-shell "$LAKE" build 5>&1 >"$WORK/lowfds.build.out" 2>&1 &
    echo $! > "$pidf"
    if wait $!; then echo "exit=0"; else echo "exit=$?"; fi
  )
  printf '%s\n' "$out" > "$cap"
) &
sub=$!
wait_gone "$sub" 120 || fail "\$(lake build) did not return within 120 s: a process still holds its pipe"
wait "$sub" || true
cat "$cap" "$WORK/lowfds.build.out"
grep -qx "exit=0" "$cap" || fail "the build in \$(lake build) failed"
client=$(cat "$pidf")
expect_resident "$client"
if resident_on; then
  test_exp "$(rfield "$client" newProcess)" = true
  p=$(builder_of "$client")
  # The start shell stays as the process's parent
  test_exp "$(readlink -f "/proc/$(proc_stat_field "$p" 4)/exe")" = "$(readlink -f /bin/sh)"
  links=$(fd_links "$p")
  echo "descriptors of $p:"; echo "$links"
  ! grep -qxF "$(cat "$pipef")" <<<"$links" || fail "the process $p holds the caller's pipe on descriptor 5"
fi

# --- cookieLink ---

echo "# cookieLink: a link at a new process's secrets/<id>.tmp is not followed: the process does not start, the build runs in its client (start-failed), and the link's target keeps its bytes"
if resident_on; then
  stop_residents
  cd "$WS"
  target=$WORK/cookie-target
  printf 'planted\n' > "$target"
  # The process waits 5 s before it reads its pod entry, and writes its cookie after that: the link goes in meanwhile
  rbuild_bg LAKE_RESIDENT_START_DELAY_MS=5000 --
  c=$RB_PID
  poll 10 pod_reserved_id >/dev/null || fail "cookieLink: client $c reserved no pod entry within 10 s"
  id=$(pod_reserved_id)
  tmp=$(resident_secret_root)/$id.tmp
  ln -s "$target" "$tmp"
  await_client "$c" 120
  linked=0
  if [ -L "$tmp" ]; then linked=1; fi
  rm -f "$tmp"
  rshow
  [ "$(cat "$target")" = planted ] || fail "cookieLink: the process wrote its cookie through the link at secrets/<id>.tmp"
  want_exit 0
  [ "$linked" = 1 ] || fail "cookieLink: the link at $tmp is gone"
  expect_local "$c" start-failed
  [ ! -e "$(resident_secret "$id")" ] || fail "cookieLink: the process that did not start left its secret"
fi

resident_end
