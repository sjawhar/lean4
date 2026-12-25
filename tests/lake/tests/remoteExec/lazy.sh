# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-keep.sh
REMOTE_FIXTURES="$HERE/../remoteExec"
LAZY_CHECK="$REMOTE_FIXTURES/lazy_check.py"
export PYTHONDONTWRITEBYTECODE=1
unset LAKE_REMOTE_EXEC_LAZY

chain=(T.A T.B T.C)
imports=(T.A:olean T.B:olean)
module_imports=(M:olean M:olean.server M:olean.private M:ir.sig M:ir)
C_HEADER='{"isModule":false,"imports":[{"module":"T.B","isMeta":false,"isExported":true,"importAll":false}]}'

# Use one action cache per test, and one Lake cache per tree unless a row shares it explicitly.
new_chain() {
  make_chain "$W/$1"
  export LAKE_CACHE_DIR="$W/$1-cache"
}

seed_chain() {
  new_chain seed
  LAKE_REMOTE_EXEC_LAZY=0 remote_build seed "$W/seed" "${@:-T.C}"
}

fresh_chain() {
  local name=$1
  shift
  new_chain "$name"
  LAKE_REMOTE_EXEC_LAZY=1 remote_build "$name" "$W/$name" "${@:-T.C}"
}

# Separate the command's stdout (e.g. setup JSON) from its diagnostics. `serve` with SERVE_MARK set runs through
# `serve_marked`, and SERVE_MARK then exists if the server started.
lake_at() (
  local label=$1 tree=$2 status=0
  shift 2
  cd "$tree" || exit 1
  export FAKE_LOG="$W/$label.requests" LAKE_REMOTE_EXEC_LOG="$W/$label.jsonl"
  echo '$' lake "$@" "($label)"
  if [ "${1:-}" = serve ] && [ -n "${SERVE_MARK:-}" ]; then
    serve_marked "$label" "$PWD" "${@:2}" || status=$?
    if [ -e "$W/$label.started" ]; then : > "$SERVE_MARK"; fi
  else
    "$LAKE" "$@" > "$W/$label.stdout" 2> "$W/$label.stderr" || status=$?
  fi
  cat "$W/$label.stdout" "$W/$label.stderr"
  return "$status"
)

service_at() {
  LAKE_REMOTE_EXEC=grpc://fake:1 lake_at "$@"
}

status_is() {
  local expected=$1 status=0
  shift
  "$@" || status=$?
  if [ "$expected" = nonzero ]; then
    test_exp "$status" != 0
  else
    test_exp "$status" = "$expected"
  fi
}

lazy_check() { "$PYTHON" "$LAZY_CHECK" "$@"; }
requests() { lazy_check requests "$W/$1.requests" "${@:2}"; }
module_runs() { lazy_check runs "$W/$1.requests" LeanModule "${@:2}"; }
materialized() { lazy_check materialized "$W/$1.requests"; }
remote_digest() { lazy_check digest "$1" "$2" "$3"; }
held_only() { lazy_check held "$@"; }
files_match() { lazy_check files "$@"; }

assert_held() {
  test_cmd_eq '' materialized "$1"
  for mod in "${@:3}"; do held_only "$2" "$mod"; done
}

match_command() {
  lazy_check text "$W/$1.stdout" "$2" "$LAKE_REMOTE_EXEC_SYSROOT" > "$W/$1.stdout.norm"
  lazy_check text "$W/$3.stdout" "$4" "$LAKE_REMOTE_EXEC_SYSROOT" > "$W/$3.stdout.norm"
  test_cmd diff -u "$W/$1.stdout.norm" "$W/$3.stdout.norm"
}

# with_toolchain [DIR]: put the tested Lake beside Lean so it uses the toolchain's libraries, and export LAKE as it.
# Where the tested Lake is the sysroot's own `bin/lake` (as in the toolchain build's tests), `DIR/bin/lake` is a symbolic
# link to it: Lake then runs from the shared toolchain (`IO.appPath` resolves the link), whose admission holds. Else it
# is a copy. Never a hard link: a link moves the status-change time of the shared toolchain's `bin/lake`, which the
# admission of every other build compares (`compiler-digest.verified`), so every build beside it would find the toolchain
# not admitted (as remoteExec/toolchain.sh's `toolchain`). A `lean` replaced in DIR is another compiler: Lake does not
# admit a toolchain whose files differ from its manifest, so no test replaces it (`serve_marked` sees the server start).
with_toolchain() {
  local dir=$W/${1:-toolchain} sysroot=$LAKE_REMOTE_EXEC_SYSROOT path
  mkdir -p "$dir/bin"
  for path in "$sysroot"/*; do [ "${path##*/}" = bin ] || ln -s "$path" "$dir/"; done
  for path in "$sysroot"/bin/*; do [ "${path##*/}" = lake ] || ln -s "$path" "$dir/bin/"; done
  path=$(command -v "$LAKE")
  if [ "$(realpath "$path")" = "$(realpath "$sysroot/bin/lake" 2>/dev/null)" ]; then
    ln -s "$path" "$dir/bin/lake"
  else
    cp "$path" "$dir/bin/lake"
  fi
  export LAKE="$dir/bin/lake"
}

# server_under PID: a `lean --server` runs in the process tree of PID
server_under() {
  local p q
  for p in /proc/[0-9]*; do
    tr '\0' ' ' < "$p/cmdline" 2> /dev/null | grep -q -- 'bin/lean --server' || continue
    q=${p#/proc/}
    while [ -n "$q" ] && [ "$q" -gt 1 ]; do
      [ "$q" = "$1" ] && return 0
      q=$(awk '{print $4}' "/proc/$q/stat" 2> /dev/null) || break
    done
  done
  return 1
}

# serve_marked LABEL DIR [ARG...]: `$LAKE serve ARG...` in DIR, with its output in $W/LABEL.stdout and $W/LABEL.stderr
# and its stdin a FIFO that stays open until a `lean --server` runs under it or `lake serve` exits. If a server started,
# $W/LABEL.started exists, and SERVE_CHECK, if set, ran in DIR while it ran (its status in $W/LABEL.check). Then the FIFO
# closes, as `< /dev/null` would have at once, and the server reads its end. Returns the status of `lake serve`.
serve_marked() {
  local label=$1 dir=$2 fifo pid hold st=0
  shift 2
  fifo="$W/$label.stdin"
  rm -f "$fifo" "$W/$label.started" "$W/$label.check"
  mkfifo "$fifo"
  exec {hold}<> "$fifo"
  (cd "$dir" && exec timeout 120 "$LAKE" serve "$@" < "$fifo" > "$W/$label.stdout" 2> "$W/$label.stderr") &
  pid=$!
  while kill -0 "$pid" 2> /dev/null; do
    if server_under "$pid"; then
      : > "$W/$label.started"
      if [ -n "${SERVE_CHECK:-}" ]; then
        local cst=0
        (cd "$dir" && eval "$SERVE_CHECK") || cst=$?
        echo "$cst" > "$W/$label.check"
      fi
      break
    fi
    sleep 0.05
  done
  exec {hold}>&-
  wait "$pid" || st=$?
  rm -f "$fifo"
  return "$st"
}
