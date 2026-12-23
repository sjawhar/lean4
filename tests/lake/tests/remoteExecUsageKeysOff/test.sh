#!/usr/bin/env bash
# A keep that Lake made with every finer usage key on is not served to a build whose LAKE_USAGE_KEYS_OFF names the
# kept module's key, through the routes that reach another tree or client: the shared remote cache's alias of a kept
# module (`alias`) and the build service (`svc_*`). In state 1, Z gains a simp lemma that B's `simp` query cannot
# return, so with the `simp` key on B is kept, and with `simp` read whole B must compile. ../usageDecideRecords/check.py
# reads each build's decision records (LAKE_USAGE_DECISIONS).
#
#   alias          a new tree that reads the remote cache of a writer that kept B and published its alias: B is not
#                  restored through the alias, and compiles; if it is decided, the cause is `key-off`
#   svc_same       the service client's own tree, again with `simp` off: B is decided again (cause `key-off`) and its
#                  compile runs on the service
#   svc_cache      a new tree on the client's Lake cache, with `simp` off: the same, its candidate from the usage index
#   svc_service    a new tree that shares only the service: the service runs B, as it holds no keep, only the results
#                  of the actions it ran
#
# Each `*_ctl` control is its case with the key on, which must be served the keep. Prints one `CASE <name>: PASS|FAIL`
# line per case and exits 1 if any fails; `CASES` (space-separated names) runs those cases only, and fails on a name
# that is no case.
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-keep.sh
source ../remoteCache/lib.sh
# Each case runs under `set -e` in a subshell of its own, so that a failure fails only its case.
set +e

CHECK="$HERE/../usageDecideRecords/check.py"
MODS=T/A,T/Z,T/B

# tk_tree DIR -- B's `simp` proves `myF (myG 3) = 3` with A's lemma and prints 1; Z is imported by B and unused by it.
tk_tree() {
  make_pkg "$1"
  printf 'def myF (n : Nat) : Nat := n\ndef myG (n : Nat) : Nat := n\n@[simp] theorem myF_myG (n : Nat) : myF (myG n) = n := rfl\n' \
    > "$1/T/A.lean"
  printf 'import T.A\ndef z0 : Nat := 0\n' > "$1/T/Z.lean"
  printf 'import T.A\nimport T.Z\ndef v : Nat := by\n  first | (suffices _h : myF (myG 3) = 3 from 1; (simp); done) | exact 2\n#eval v\n' \
    > "$1/T/B.lean"
}
# z_edit DIR -- state 1: a simp lemma about a constant that B never queries
z_edit() {
  printf 'def zNew (n : Nat) : Nat := n\n@[simp] theorem zNew_eq (n : Nat) : zNew n = n := rfl\n' >> "$1/T/Z.lean"
}
# copy_sources SRC DIR -- a new tree with SRC's sources and no build directory
copy_sources() {
  mkdir -p "$2"
  cp -r "$1/lakefile.toml" "$1/T" "$2/"
}

# rec_build / rec_remote LABEL TREE ARGS... -- `build_at` / `remote_build`, with the decision records in LABEL.decisions
rec_build() { LAKE_USAGE_DECISIONS="$W/$1.decisions" build_at "$@"; }
rec_remote() { LAKE_USAGE_DECISIONS="$W/$1.decisions" remote_build "$@"; }
# check_decisions LABEL EXPECT... -- the decision records of build LABEL meet each EXPECT (see check.py)
check_decisions() {
  local label=$1
  shift
  test_cmd "$PYTHON" -B "$CHECK" "$W/$label.decisions" "$MODS" "$@"
}

# The writer: state 0 compiles and publishes every module, state 1 keeps B and publishes B's alias, which names the
# state-0 compile.
alias_writer() {
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true LAKE_CACHE_DIR="$W/alias-writer-cache"
  export LAKE_REMOTE_CACHE=ok LAKE_REMOTE_CACHE_QUEUE=true LAKE_REMOTE_CACHE_ALIASES=true LAKE_REMOTE_CACHE_CLAIMS=false
  local tree="$W/alias" compiled kept
  tk_tree "$tree"
  rec_build alias-s0 "$tree" T.B
  check_decisions alias-s0 T/B:terminal=compiled
  LAKE_CACHE_KEY=mock:key test_run -d "$tree" cache push --wait
  compiled=$(dep_hash "$tree/$OUT/B.trace")
  z_edit "$tree"
  rec_build alias-s1 "$tree" -v T.B
  check_decisions alias-s1 T/B:terminal=kept
  kept=$(dep_hash "$tree/$OUT/B.trace")
  LAKE_CACHE_KEY=mock:key test_run -d "$tree" cache push --wait
  test_cmd "$PYTHON" "$HERE/../usageCutoffRemote/store.py" kept "$STORE_DIR/a0/$(remote_scope cutoff)" T.B "$kept" \
    "$compiled"
}
# alias_reader LABEL -- a new tree at the writer's state 1, with a Lake cache of its own, that reads the writer's
# remote cache
alias_reader() {
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true LAKE_CACHE_DIR="$W/$1-cache"
  export LAKE_REMOTE_CACHE=ok LAKE_REMOTE_CACHE_CLAIMS=false
  copy_sources "$W/alias" "$W/$1"
  rec_build "$1" "$W/$1" -v T.B
}
case_alias_ctl() {
  alias_reader alias-ctl
  match_text 'remote cache alias: restored the compile of input' "$W/alias-ctl.out"
  check_decisions alias-ctl T/B:terminal=kept
}
case_alias() {
  LAKE_USAGE_KEYS_OFF=simp alias_reader alias-off
  no_match_text 'remote cache alias: restored' "$W/alias-off.out"
  check_decisions alias-off T/B:terminal=compiled
  # A reader that has no earlier compile of B to decide on compiles it undecided
  if "$PYTHON" -B "$CHECK" "$W/alias-off.decisions" "$MODS" T/B:noattempt > /dev/null; then
    echo "T.B: no decision attempt"
  else
    check_decisions alias-off T/B:site.cause=key-off
  fi
}

# The service client: B compiled on the service in state 0 and kept before sending in state 1, with an artifact cache.
svc_writer() {
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true LAKE_CACHE_DIR="$W/svc-cache" FAKE_CAS="$W/svc-cas"
  tk_tree "$W/svc"
  rec_remote svc-s0 "$W/svc" T.B
  test_cmd_eq $'executed T.A\nexecuted T.B\nexecuted T.Z' remote_results svc-s0
  z_edit "$W/svc"
  rec_remote svc-s1 "$W/svc" -v T.B
  test_cmd_eq 'kept T.B' remote_results svc-s1 kept
  check_decisions svc-s1 T/B:terminal=kept
}
# svc_client LABEL TREE [CACHE] -- TREE built in service mode with copies of the client's service and, unless CACHE is
# `empty`, of its Lake cache
svc_client() {
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true LAKE_CACHE_DIR="$W/$1-cache" FAKE_CAS="$W/$1-cas"
  cp -r "$W/svc-cas" "$FAKE_CAS"
  if [ "${3:-}" != empty ]; then cp -r "$W/svc-cache" "$LAKE_CACHE_DIR"; fi
  rec_remote "$1" "$2" -v T.B
}
case_svc_same_ctl() {
  cp -r "$W/svc" "$W/svc-same-ctl"
  svc_client svc-same-ctl "$W/svc-same-ctl"
  hello_only svc-same-ctl
  match_text 'local-cache T.B' <(remote_results svc-same-ctl)
  check_decisions svc-same-ctl T/B:terminal=traceReuse
}
case_svc_same() {
  cp -r "$W/svc" "$W/svc-same-off"
  LAKE_USAGE_KEYS_OFF=simp svc_client svc-same-off "$W/svc-same-off"
  check_decisions svc-same-off T/B:attempt=compile@trace T/B:site.cause=key-off T/B:terminal=serviceHit
  match_text 'executed T.B' <(remote_results svc-same-off)
}
case_svc_cache_ctl() {
  copy_sources "$W/svc" "$W/svc-cache-ctl"
  svc_client svc-cache-ctl "$W/svc-cache-ctl"
  hello_only svc-cache-ctl
  match_text 'local-cache T.B' <(remote_results svc-cache-ctl)
  check_decisions svc-cache-ctl T/B:terminal=inputHashRestore
}
case_svc_cache() {
  copy_sources "$W/svc" "$W/svc-cache-off"
  LAKE_USAGE_KEYS_OFF=simp svc_client svc-cache-off "$W/svc-cache-off"
  check_decisions svc-cache-off T/B:attempt=compile@index T/B:site.cause=key-off T/B:terminal=serviceHit
  match_text 'executed T.B' <(remote_results svc-cache-off)
}
case_svc_service() {
  copy_sources "$W/svc" "$W/svc-service"
  LAKE_USAGE_KEYS_OFF=simp svc_client svc-service "$W/svc-service" empty
  test_cmd_eq $'cached T.A\ncached T.Z\nexecuted T.B' remote_results svc-service
  check_decisions svc-service T/B:terminal=serviceHit
}

failed=() known=()
selected() { [ -z "${CASES:-}" ] || [[ " $CASES " == *" $1 "* ]]; }
# group SETUP NAME... -- SETUP, if a case NAME is selected, then each selected `case_NAME`; a failed SETUP fails them
group() {
  local setup=$1 c ok=1 any=
  shift
  known+=("$@")
  for c; do if selected "$c"; then any=1; fi; done
  [ -n "$any" ] || return 0
  echo "### $setup"
  ( set -e; "$setup" )
  [ $? = 0 ] || ok=
  for c; do
    selected "$c" || continue
    echo "### $c"
    if [ -n "$ok" ]; then
      ( set -e; "case_$c" )
    else
      echo "$setup failed"
      false
    fi
    if [ $? = 0 ]; then echo "CASE $c: PASS"; else echo "CASE $c: FAIL"; failed+=("$c"); fi
  done
}
group alias_writer alias_ctl alias
group svc_writer svc_same_ctl svc_same svc_cache_ctl svc_cache svc_service

# A name in CASES that is no case would otherwise run nothing and pass
for c in ${CASES:-}; do
  if [[ " ${known[*]} " != *" $c "* ]]; then echo "CASE $c: FAIL (no such case)"; failed+=("$c"); fi
done
if [ ${#failed[@]} -gt 0 ]; then echo "FAILURE: ${failed[*]}"; exit 1; fi
echo "all cases passed"
