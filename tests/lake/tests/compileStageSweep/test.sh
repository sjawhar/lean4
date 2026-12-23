#!/usr/bin/env bash
# A compile removes, under its module's publication lock, the directories of its module's compiles that no compile holds
# (`Module.removeStaleStages`), and only those. Workspaces `a` and `b` require one path package `dep`, so their builds
# share `dep`'s stage directory while each holds only its own workspace's lock; `dep` has the modules `T.A` and `T.A.B`,
# neither of which imports the other. Cases (CASES, default all):
#   planted-sub  a directory `T.A.B.<pid>.<n>.<random>.tmp` whose lock nobody holds, as a crashed compile of `T.A.B`
#                leaves it: a compile of `T.A` must leave it, as it is not one of `T.A`'s; the next compile of `T.A.B`
#                removes it (the control: it is a stale directory that a sweep takes)
#   planted-bare a directory `T.A.<pid>.<n>.<random>.tmp`, empty and with no lock file, as a compile killed between
#                creating it and creating its lock leaves it: the next compile of `T.A` removes it
#   live-sub     `b`'s compile of `T.A.B` is held just after it created its directory (`StallStage.c`, `mkdir`) while
#                `a` compiles `T.A`
#   live-mkdir   the same, but `b` compiles `T.A` too
#   live-flock   `b`'s compile of `T.A` is held after it opened its lock file and before it locks it (`flock`), while
#                `a` compiles `T.A`
# In each live case `b`'s compile is then held again before `lean` starts (`LAKE_TEST_HOLD_DIR`), where it must hold a
# directory of its own: one that exists, with its lock held; and `b`'s build must succeed.
# A line `SWEEP-RESULT[CASE]: OK|BAD: ...` per case; the test fails unless each is OK, and on an empty case set.
source ../common.sh

./clean.sh
trap ./clean.sh EXIT
if [ "$UNAME" != Linux ]; then
  echo "SKIPPED: the compiles are scheduled with an LD_PRELOAD library (Linux only)"
  exit 0
fi
: "${CASES=planted-sub planted-bare live-sub live-mkdir live-flock}"
if [ -z "${CASES// /}" ]; then echo "SWEEP-SUMMARY: FAIL: no case to run"; exit 2; fi
cc -shared -fPIC -O0 -o stall-stage.so StallStage.c -ldl
GATE_LIB=$PWD/stall-stage.so
unset LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE LD_PRELOAD STAGE_GATE STAGE_GATE_AT STAGE_GATE_MODULE
# No input lock and no cache: two builds of one module in the shared build directory run side by side
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false
mkdir work

# make ROOT: the two workspaces and the package `dep` in ROOT
make() {
  mkdir -p "$1/dep/T/A" "$1/a" "$1/b"
  printf 'name = "dep"\n[[lean_lib]]\nname = "T"\n' > "$1/dep/lakefile.toml"
  printf 'def T.a : Nat := 1\n' > "$1/dep/T/A.lean"
  printf 'def T.ab : Nat := 2\n' > "$1/dep/T/A/B.lean"
  for ws in a b; do
    printf 'name = "%s"\n[[require]]\nname = "dep"\npath = "../dep"\n' "$ws" > "$1/$ws/lakefile.toml"
  done
}
# edit ROOT MOD: a change of MOD's source (`A` or `A/B`), so that its next build compiles it
edit() { printf -- '-- %s\n' "$RANDOM$RANDOM" >> "$1/dep/T/$2.lean"; }
# build ROOT WS LABEL MOD: `lake build MOD` in workspace WS, its output in work/LABEL.log; returns Lake's status
build() {
  echo "\$ (in $1/$2) lake build $4"
  (cd "$1/$2" && "$LAKE" build "$4") > "work/$3.log" 2>&1
}
# await FILE PID: waits until FILE exists, while process PID runs (at most 120 s)
await() {
  local n=0
  until [ -e "$1" ]; do
    if ! kill -0 "$2" 2>/dev/null || [ $n -ge 6000 ]; then return 1; fi
    sleep 0.02
    n=$((n + 1))
  done
}

failed=()
result() {
  echo "SWEEP-RESULT[$1]: $2"
  case "$2" in OK*) ;; *) failed+=("$1") ;; esac
}

planted() {
  local c=$1 root="$PWD/work/$1"
  make "$root"
  build "$root" a "$c-seed" T.A.B || { cat "work/$c-seed.log"; result "$c" "BAD: the seed build failed"; return; }
  local stage="$root/dep/.lake/build/stage" dir
  mkdir -p "$stage"
  if [ "$c" = planted-sub ]; then
    dir="$stage/T.A.B.4242.0.1f2e3d4c.tmp"
    mkdir "$dir"
    : > "$dir/.lock"
    : > "$dir/reads.lean.json"
  else
    dir="$stage/T.A.4242.0.1f2e3d4c.tmp"
    mkdir "$dir"
  fi
  edit "$root" A
  build "$root" a "$c-A" T.A || { cat "work/$c-A.log"; result "$c" "BAD: the build of T.A failed"; return; }
  if [ "$c" = planted-bare ]; then
    if [ -e "$dir" ]; then result "$c" "BAD: the compile of T.A left $dir"; else result "$c" "OK: removed"; fi
    return
  fi
  if [ ! -e "$dir" ]; then result "$c" "BAD: the compile of T.A removed $dir, a directory of T.A.B"; return; fi
  edit "$root" A/B
  build "$root" a "$c-AB" T.A.B || { cat "work/$c-AB.log"; result "$c" "BAD: the build of T.A.B failed"; return; }
  if [ -e "$dir" ]; then
    result "$c" "BAD: the compile of T.A.B left $dir, its own stale directory (the control)"
  else
    result "$c" "OK: T.A left it, T.A.B removed it"
  fi
}

# held_stages ROOT MOD: for each directory of MOD's compiles in ROOT's stage directory (not a submodule's), whether its
# lock file is `held` (by a compile), `free` or missing (`nolock`); `none` if there is no such directory
held_stages() {
  python3 - "$1/dep/.lake/build/stage" "$2" <<'PY'
import fcntl, os, re, sys
d, mod = sys.argv[1], sys.argv[2]
pat = re.compile(re.escape(mod) + r'\.[0-9]+\.[0-9]+\.[0-9a-f]+\.tmp$')
out = []
for n in (sorted(os.listdir(d)) if os.path.isdir(d) else []):
    if not pat.match(n) or not os.path.isdir(os.path.join(d, n)): continue
    try:
        with open(os.path.join(d, n, '.lock')) as f:
            try:
                fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB); state = 'free'
            except OSError:
                state = 'held'
    except FileNotFoundError:
        state = 'nolock'
    out.append(state)
print(','.join(out) or 'none')
PY
}

live() {
  local c=$1 root="$PWD/work/$1" gated=T.A at=mkdir
  [ "$c" = live-sub ] && gated=T.A.B
  [ "$c" = live-flock ] && at=flock
  make "$root"
  local gate="$root/gate" hold="$root/hold"
  mkdir -p "$hold"
  touch "$hold/$gated.hold"
  echo "\$ (in $root/b) lake build $gated (held at $at)"
  (cd "$root/b" && LAKE_TEST_HOLD_DIR=$hold LD_PRELOAD=$GATE_LIB STAGE_GATE=$gate STAGE_GATE_AT=$at \
    STAGE_GATE_MODULE=$gated "$LAKE" build "$gated") > "work/$c-b.log" 2>&1 &
  local b=$!
  if ! await "$gate.ready" "$b"; then
    touch "$gate.go" "$hold/$gated.go"; wait "$b"; cat "work/$c-b.log"
    result "$c" "BAD: b's compile of $gated did not reach the gate"
    return
  fi
  echo "held: $(cat "$gate.ready")"
  local arc=0
  build "$root" a "$c-a" T.A || arc=$?
  touch "$gate.go"
  local stages=unreached
  if await "$hold/$gated.started" "$b"; then stages=$(held_stages "$root" "$gated"); fi
  echo "b's directories at its hold: $stages"
  touch "$hold/$gated.go"
  local brc=0
  wait "$b" || brc=$?
  cat "work/$c-a.log" "work/$c-b.log"
  if [ "$arc" -ne 0 ]; then result "$c" "BAD: a's build of T.A failed ($arc)"
  elif [ "$stages" != held ]; then
    result "$c" "BAD: at its hold, b's compile of $gated held no directory of its own (its directories: $stages)"
  elif [ "$brc" -ne 0 ]; then result "$c" "BAD: b's build of $gated failed ($brc) after a's compile of T.A swept"
  else result "$c" "OK: b held its directory, and both builds succeeded"
  fi
}

n=0
for c in $CASES; do
  echo "=== $c"
  case $c in
    planted-*) planted "$c" ;;
    live-*) live "$c" ;;
    *) result "$c" "BAD: no such case" ;;
  esac
  n=$((n + 1))
done
if [ "$n" -eq 0 ]; then echo "SWEEP-SUMMARY: FAIL: no case ran"; exit 2; fi
if [ "${#failed[@]}" -gt 0 ]; then echo "SWEEP-SUMMARY: FAIL: ${failed[*]} (of $n)"; exit 1; fi
echo "SWEEP-SUMMARY: PASS: $n cases"
