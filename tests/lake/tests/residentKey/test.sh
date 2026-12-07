#!/usr/bin/env bash
# RESIDENT_KEY_CASES='<case> ...' runs only the named cases (the names that `enter` prints). Where it names more
# than one, each case runs alone, in a run of this script of its own, and the test fails after the last one where
# any failed.
if [ "$(wc -w <<<"${RESIDENT_KEY_CASES:-}")" -gt 1 ]; then
  failed=()
  for c in $RESIDENT_KEY_CASES; do
    rc=0
    RESIDENT_KEY_CASES=$c ./test.sh || rc=$?
    echo "residentKey case $c: exit $rc"
    if [ "$rc" != 0 ]; then failed+=("$c"); fi
  done
  if [ ${#failed[@]} -gt 0 ]; then echo "FAIL: residentKey cases ${failed[*]}"; exit 1; fi
  exit 0
fi
source ../common.sh
source ../resident-lib.sh

./clean.sh
mkdir -p work
export LAKE_RESIDENT_LOG=${LAKE_RESIDENT_LOG:-$PWD/work/produced.resident.log}
resident_setup
WORK=$RESIDENT_TEST_DIR/work
ORIGINAL_LAKE=$(realpath "$(command -v "$LAKE")")
LAKE=$ORIGINAL_LAKE
# Selecting a copied executable must not also change the environment part of the key.
export -n LAKE
export LAKE_ARTIFACT_CACHE=false LAKE_NO_CACHE=true LAKE_RESIDENT_IDLE=60
export LAKE_RESIDENT_POD_MAX=2
unset LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE LAKE_RESIDENT_ENV_IGNORE
read -r ONLY_CASE <<<"${RESIDENT_KEY_CASES:-}" || true
RAN_CASES=0

# Fixtures.lean parses these files of fixtures/, captured from /proc, not synthetic output:
# limits{,-fsize}-{gvisor,runc}.txt: cat /proc/self/limits, also under ulimit -f 1000.
# status{,-xfsz}-{gvisor,runc}.txt: cat /proc/self/status, also under trap '' XFSZ.
# maps-{release,static}-{gvisor,runc}.txt: cat /proc/<lake-pid>/maps during lake env sleep 30.
# work/ has no lakefile, so this `lake env` loads no workspace.
(cd "$WORK" && test_cmd "$LAKE" env lean --run "$RESIDENT_TEST_DIR/Fixtures.lean" "$RESIDENT_TEST_DIR/fixtures")

# These cases change the real client's limits, signals, and executable through the CLI.
declare -A CLIENT_OUTPUTS=()
GATES=()
key_cleanup() {
  local rc=$? pid gate
  set +e
  for gate in "${GATES[@]}"; do touch "$gate"; done
  for pid in "${!CLIENT_OUTPUTS[@]}"; do kill -KILL "$pid" 2>/dev/null; done
  (exit "$rc")
  resident_cleanup
}
trap key_cleanup EXIT

poll() {
  local seconds=$1; shift
  local i
  for i in $(seq $((seconds * 10))); do
    if "$@"; then return 0; fi
    sleep 0.1
  done
  return 1
}
not_running() { ! kill -0 "$1" 2>/dev/null; }
wait_input_exit() {
  poll 1 not_running "$1" || not_running "$1" || fail "resident $1 survived a changed input for 1 s"
}
start_build() {
  rbuild_bg "$@"
  CLIENT_OUTPUTS[$RB_PID]=$RB_OUT
}
collect() {
  local pid=$1
  if ! poll 120 not_running "$pid"; then
    kill -KILL "$pid" 2>/dev/null || true
    fail "client $pid exceeded 120 s"
  fi
  rwait "$pid"
  RB_PID=$pid
  RB_OUT=${CLIENT_OUTPUTS[$pid]}
  unset "CLIENT_OUTPUTS[$pid]"
}
build() { start_build "$@"; collect "$RB_PID"; }
want_exit() {
  if [ "$RB_EXIT" != "$1" ]; then cat "$RB_OUT"; fail "want exit $1, got $RB_EXIT"; fi
}
enter() {
  stop_residents
  echo "case $1"
  CASE=$1
  mkdir -p "$WORK/$1"
  cp -r "$RESIDENT_TEST_DIR/lakefile.lean" "$RESIDENT_TEST_DIR/P.lean" \
    "$RESIDENT_TEST_DIR/leanDep" "$RESIDENT_TEST_DIR/tomlDep" "$WORK/$1/"
  chmod -R u+w "$WORK/$1"
  cd "$WORK/$1"
  GATES+=("$PWD/go")
}
first() {
  build "$@"
  want_exit 0
  expect_resident "$RB_PID"
  OLD_BUILDER=$(builder_of "$RB_PID")
}
same_builder() {
  expect_resident "$RB_PID"
  if [ "$RESIDENT_OFF" = 0 ]; then
    test_exp "$(builder_of "$RB_PID")" = "$OLD_BUILDER"
    test_exp "$(rfield "$RB_PID" newProcess)" = false
  fi
}
new_builder() {
  expect_resident "$RB_PID"
  if [ "$RESIDENT_OFF" = 0 ]; then
    test_exp "$(builder_of "$RB_PID")" != "$OLD_BUILDER"
    test_exp "$(rfield "$RB_PID" newProcess)" = true
    wait_gone "$OLD_BUILDER" 5
  fi
}
record_for() {
  local f
  for f in "$LAKE_RESIDENT_DIR"/*.json; do
    [ -f "$f" ] || continue
    if jq -e --argjson p "$1" '.pid == $p' "$f" >/dev/null; then printf '%s\n' "$f"; return 0; fi
  done
  return 1
}
replace_identity() { cp "$1" "$1.new"; mv "$1.new" "$1"; }

# against_fresh [NAME=VALUE ...] -- ARGS: builds the changed tree in the case's process, and the same tree, copied to
# $FRESH before that build, with a fresh Lake (LAKE_RESIDENT=0). RB_PID, RB_EXIT and RB_OUT stay those of the build in
# the case's process; FRESH_EXIT and FRESH_OUT are the fresh build's.
against_fresh() {
  local live=$PWD pid code out
  FRESH=$WORK/$CASE-fresh
  rm -rf "$FRESH"
  cp -a . "$FRESH"
  build "$@"
  pid=$RB_PID code=$RB_EXIT out=$RB_OUT
  cd "$FRESH"
  build LAKE_RESIDENT=0 "$@"
  cd "$live"
  expect_local "$RB_PID" off
  FRESH_EXIT=$RB_EXIT FRESH_OUT=$RB_OUT
  RB_PID=$pid RB_EXIT=$code RB_OUT=$out
}
# both_exit CODE: the fresh build and the case's build exited CODE
both_exit() {
  test_exp "$FRESH_EXIT" = "$1"
  want_exit "$1"
}
# same_value FILE VALUE: the fresh build and the case's build each wrote VALUE to FILE
same_value() {
  test_exp "$(cat "$FRESH/$1")" = "$2"
  test_exp "$(cat "$1")" = "$2"
}

# describe DIR VALUE: makes VALUE the `description` of the dependency in DIR (Lean's leanDep or TOML's tomlDep)
describe() {
  local f
  if [ -f "$1/lakefile.lean" ]; then
    f=$1/lakefile.lean
    printf 'module\nimport Lake\nopen Lake DSL\n\npublic section\n\npackage leanDep where\n  description := "%s"\n' \
      "$2" > "$f.new"
  else
    f=$1/lakefile.toml
    printf 'name = "tomlDep"\ndescription = "%s"\n' "$2" > "$f.new"
  fi
  mv "$f.new" "$f"
}
# dep_info: the target depInfo writes the descriptions of leanDep and tomlDep in the loaded workspace (`one one`)
dep_info() {
  describe leanDep one
  describe tomlDep one
  cat >> lakefile.lean <<'EOF'

target depInfo pkg : Unit := Job.async do
  let some leanPkg ← findPackageByName? `leanDep | error "residentKey: no leanDep"
  let some tomlPkg ← findPackageByName? `tomlDep | error "residentKey: no tomlDep"
  IO.FS.writeFile (pkg.dir / "depInfo") s!"{leanPkg.description} {tomlPkg.description}"
EOF
}
# alt_dep: leanDepAlt, a package leanDep whose description is `alt`; override_lean_dep prints the package
# overrides that load leanDep from it
alt_dep() {
  cp -r leanDep leanDepAlt
  describe leanDepAlt alt
}
override_lean_dep() {
  printf '{"version":"1.3.0","packages":[{"type":"path","scope":"","name":"leanDep","inherited":false,'
  printf '"dir":"./leanDepAlt","configFile":"lakefile.lean","manifestFile":"lake-manifest.json"}]}\n'
}

# run_cases CASE ...: runs each case (`case_<CASE>`) in order; with RESIDENT_KEY_CASES, only the case it names
run_cases() {
  local c
  for c in "$@"; do
    if [ -n "$ONLY_CASE" ] && [ "$c" != "$ONLY_CASE" ]; then continue; fi
    "case_$c"
    RAN_CASES=$((RAN_CASES + 1))
  done
}

# idle + another environment: terminate the old process and inherit the new values (S2).
case_envChange() {
  enter envChange
  first RESIDENT_KEY_VALUE=one -- observe
  build RESIDENT_KEY_VALUE=two -- observe
  want_exit 0
  new_builder
  test_exp "$(head -n 1 observed)" = two
}

case_envChange-lakeSetting() {
  enter envChange-lakeSetting
  first LAKE_USAGE_CUTOFF=0 -- P
  build LAKE_USAGE_CUTOFF=1 -- P
  want_exit 0
  new_builder
}

# idle + changed /proc/self/limits (D2 condition 4). The wrapper execs Lake, preserving RB_PID.
case_limitsChange() {
  enter limitsChange
  first -- observe
  printf '#!/usr/bin/env bash\nulimit -f 1000\nexec %q "$@"\n' "$ORIGINAL_LAKE" > limited-lake
  chmod +x limited-lake
  LAKE=$PWD/limited-lake
  build -- observe
  LAKE=$ORIGINAL_LAKE
  want_exit 0
  new_builder
  if [ "$RESIDENT_OFF" = 0 ]; then
    grep -Eq '^Max file size[[:space:]]+1024000[[:space:]]+1024000[[:space:]]+bytes' \
      "/proc/$(builder_of "$RB_PID")/limits"
  fi
}

# The key includes SigIgn only where the kernel provides it (runc, but not gVisor).
case_limitsChange-signals() {
  enter limitsChange-signals
  first -- observe
  printf '#!/usr/bin/env bash\ntrap "" XFSZ\nexec %q "$@"\n' "$ORIGINAL_LAKE" > ignoring-lake
  chmod +x ignoring-lake
  LAKE=$PWD/ignoring-lake
  build -- observe
  LAKE=$ORIGINAL_LAKE
  want_exit 0
  if grep -q '^SigIgn:' /proc/self/status; then new_builder; else same_builder; fi
  if [ "$RESIDENT_OFF" = 0 ] && grep -q '^SigIgn:' /proc/self/status; then
    sigign=$(grep '^SigIgn:' "/proc/$(builder_of "$RB_PID")/status")
    sigign=${sigign#*:}
    test_exp "$((16#${sigign//[[:space:]]/} & (1 << 24)))" -ne 0
  fi
}

# idle + PI_TOOL_CALL_ID (built-in ignore) or an explicitly ignored name: reuse, but apply values.
case_ignoredVar() {
  enter ignoredVar
  first RESIDENT_KEY_VALUE=stable PI_TOOL_CALL_ID=first RESIDENT_IGNORED=one LAKE_RESIDENT_ENV_IGNORE=RESIDENT_IGNORED -- observe
  build RESIDENT_KEY_VALUE=stable PI_TOOL_CALL_ID=second RESIDENT_IGNORED=two LAKE_RESIDENT_ENV_IGNORE=RESIDENT_IGNORED -- observe
  want_exit 0
  same_builder
  test_exp "$(cat observed)" = $'stable\nsecond\ntwo'
}

# A copied stub may need its original lib/ beside bin/. No link is made to the executable:
# changing the copy's identity must not change the shared test runner's Lake identity.
copy_lake() {
  local dest=$1 prefix
  prefix=$(dirname "$(dirname "$ORIGINAL_LAKE")")
  mkdir -p "$dest/bin"
  cp "$ORIGINAL_LAKE" "$dest/bin/lake"
  chmod u+wx "$dest/bin/lake"
  if [ -d "$prefix/lib" ]; then ln -s "$prefix/lib" "$dest/lib"; fi
  ln -s "$LEAN_SYSROOT/bin/lean" "$dest/bin/lean"
}

# idle + different executable paths: leave the first process alone, build locally (S1, D4).
case_otherLakeBuild() {
  enter otherLakeBuild
  LAKE=$WORK/lake-a/bin/lake
  first -- observe
  LAKE=$WORK/lake-b/bin/lake
  build -- observe
  LAKE=$ORIGINAL_LAKE
  want_exit 0
  expect_local "$RB_PID" other-lake-build
  if [ "$RESIDENT_OFF" = 0 ]; then test_cmd kill -0 "$OLD_BUILDER"; fi
}

# idle + same paths, changed ctime: start a new process, never other-lake-build.
# Start the client immediately after ln so it also exercises the client side of the 1 s timer race.
case_lakeBuildChangeRace() {
  enter lakeBuildChangeRace
  LAKE=$WORK/lake-a/bin/lake
  first -- observe
  ln "$WORK/lake-a/bin/lake" "$WORK/lake-a/bin/ctime-link"
  build -- observe
  LAKE=$ORIGINAL_LAKE
  want_exit 0
  new_builder
  rm "$WORK/lake-a/bin/ctime-link"
}

# idle + mapped executable identity change: the timer exits before any next build (S2).
case_lakeBuildChange() {
  [ "$RESIDENT_OFF" = 0 ] || return 0
  enter lakeBuildChange
  LAKE=$WORK/lake-a/bin/lake
  first -- observe
  touch "$WORK/lake-a/bin/lake"
  wait_input_exit "$OLD_BUILDER"
  build -- observe
  LAKE=$ORIGINAL_LAKE
  want_exit 0
  new_builder
}

# Each loadInputs-* case changes one input of the load that S2 does not name (the state table, "The load") so that
# the result changes: the case's process gives the result of a fresh Lake on the same changed tree (S1).

# A dependency's lakefile gives its description, which the root's target depInfo reads from the loaded workspace.
dep_lakefile() {
  enter "loadInputs-$1-lakefile"
  dep_info
  first -- depInfo
  test_exp "$(cat depInfo)" = 'one one'
  describe "$1" two
  against_fresh -- depInfo
  both_exit 0
  same_builder
  if [ "$1" = leanDep ]; then same_value depInfo 'two one'; else same_value depInfo 'one two'; fi
}
case_loadInputs-leanDep-lakefile() { dep_lakefile leanDep; }
case_loadInputs-tomlDep-lakefile() { dep_lakefile tomlDep; }

# Another fresh Lake writes the root's config olean with another -K value: not a resident build and not
# LAKE_RESIDENT=0. A fresh Lake imports that olean, whose trace matches the lakefile.
case_loadInputs-lakefileOlean() {
  enter loadInputs-lakefileOlean
  first -- configured
  test_exp "$(cat configured)" = default
  timeout 60 "$LAKE" -R -Kmarker=olean resolve-deps > resolve.out 2>&1 || { cat resolve.out; fail "resolve-deps failed"; }
  against_fresh -- configured
  both_exit 0
  same_builder
  same_value configured olean
}

# A trace of another platform: Lake elaborates the lakefile again, with the -K values that the trace names.
case_loadInputs-lakefileTrace() {
  enter loadInputs-lakefileTrace
  first -- configured
  test_exp "$(cat configured)" = default
  trace=.lake/config/0/lakefile.olean.trace
  test_exp -f "$trace"
  jq '.platform = "residentKey" | .options = {marker: "trace"}' "$trace" > "$trace.new"
  mv "$trace.new" "$trace"
  against_fresh -- configured
  both_exit 0
  same_builder
  same_value configured trace
}

case_loadInputs-packageOverrides() {
  enter loadInputs-packageOverrides
  dep_info
  alt_dep
  first -- depInfo
  test_exp "$(cat depInfo)" = 'one one'
  override_lean_dep > .lake/package-overrides.json
  against_fresh -- depInfo
  both_exit 0
  same_builder
  same_value depInfo 'alt one'
}

# The LAKE_CONFIG file names a default cache service that it does not define: the load fails.
case_loadInputs-lakeConfig() {
  enter loadInputs-lakeConfig
  printf '# first system configuration\n' > settings.toml
  first LAKE_CONFIG="$PWD/settings.toml" -- observe
  printf '[cache]\ndefaultService = "absent"\n' > settings.toml.new
  mv settings.toml.new settings.toml
  against_fresh LAKE_CONFIG="$PWD/settings.toml" -- observe
  test_exp "$FRESH_EXIT" != 0
  match_text 'default cache service `absent` is not defined' "$FRESH_OUT"
  want_exit "$FRESH_EXIT"
  same_builder
  match_text 'default cache service `absent` is not defined' "$RB_OUT"
}

case_loadInputs-packagesFile() {
  enter loadInputs-packagesFile
  dep_info
  alt_dep
  printf '{"version":"1.3.0","packages":[]}\n' > packages.json
  first -- --packages packages.json depInfo
  test_exp "$(cat depInfo)" = 'one one'
  override_lean_dep > packages.json.new
  mv packages.json.new packages.json
  against_fresh -- --packages packages.json depInfo
  both_exit 0
  same_builder
  same_value depInfo 'alt one'
}

case_loadInputs-packagesOption() {
  enter loadInputs-packagesOption
  dep_info
  alt_dep
  override_lean_dep > packages.json
  first -- depInfo
  test_exp "$(cat depInfo)" = 'one one'
  against_fresh -- --packages packages.json depInfo
  both_exit 0
  same_builder
  same_value depInfo 'alt one'
}

case_loadInputs-configFileOption() {
  enter loadInputs-configFileOption
  sed 's/getD "default"/getD "alternate"/' lakefile.lean > alternate.lean
  first -- configured
  test_exp "$(cat configured)" = default
  against_fresh -- -f alternate.lean configured
  both_exit 0
  same_builder
  same_value configured alternate
}

# -R elaborates the lakefile again at each build that gives it, also with unchanged options. The lakefile's
# elaborated value reads elab.txt, which no input of the load names.
case_loadInputs-R() {
  enter loadInputs-R
  cat >> lakefile.lean <<'EOF'

def elaboratedValue : String := include_str "elab.txt"

target elaborated pkg : Unit := Job.async do
  IO.FS.writeFile (pkg.dir / "elaborated") elaboratedValue
EOF
  printf one > elab.txt
  first -- elaborated
  test_exp "$(cat elaborated)" = one
  printf two > elab.txt
  # Without -R, a fresh Lake imports the config olean of the first build.
  against_fresh -- elaborated
  both_exit 0
  same_builder
  same_value elaborated one
  against_fresh -- -R elaborated
  both_exit 0
  same_builder
  same_value elaborated two
  printf three > elab.txt
  against_fresh -- -R elaborated
  both_exit 0
  same_builder
  same_value elaborated three
}

# Each git check has its own case. Git work stays under work/ and uses no network.
# The only commits here are fixture history in newly made, disposable repositories.
# make_git_dep [BRANCH]: requires gitDep from origin/ at its first commit ($rev), or at BRANCH, made at that commit.
make_git_dep() {
  local input
  mkdir -p origin
  printf 'name = "gitDep"\n' > origin/lakefile.toml
  printf 'one\n' > origin/data.txt
  git -C origin init -q
  git -C origin -c user.name=test -c user.email=test@example.com add .
  git -C origin -c user.name=test -c user.email=test@example.com commit -qm one
  rev=$(git -C origin rev-parse HEAD)
  input=$rev
  if [ -n "${1:-}" ]; then git -C origin checkout -q -b "$1"; input=$1; fi
  printf '\nrequire gitDep from git "%s" @ "%s"\n' "$PWD/origin" "$input" >> lakefile.lean
}
# commit_origin TEXT: a new commit of origin/, whose data.txt is TEXT
commit_origin() {
  printf '%s\n' "$1" > origin/data.txt
  git -C origin -c user.name=test -c user.email=test@example.com commit -qam "$1"
}

# --update loads again at each build that gives it: each takes the newest commit of the required branch.
case_loadInputs-update() {
  local dep text
  enter loadInputs-update
  make_git_dep resident
  first -- observe
  dep=$PWD/.lake/packages/gitDep
  test_exp "$(git -C "$dep" rev-parse HEAD)" = "$rev"
  for text in two three; do
    commit_origin "$text"
    against_fresh -- --update observe
    both_exit 0
    same_builder
    test_exp "$(git -C "$FRESH/.lake/packages/gitDep" rev-parse HEAD)" = "$(git -C origin rev-parse HEAD)"
    test_exp "$(git -C "$dep" rev-parse HEAD)" = "$(git -C origin rev-parse HEAD)"
  done
}

# A load-only Lake.Env field changes without changing the environment key: LAKE_PKG_URL_MAP gives gitDep another
# URL, which the load sets as the remote of its repository.
case_loadInputs-lakeEnv() {
  local dep
  enter loadInputs-lakeEnv
  make_git_dep
  git clone -q origin mirror
  first LAKE_RESIDENT_ENV_IGNORE=LAKE_PKG_URL_MAP -- observe
  dep=$PWD/.lake/packages/gitDep
  test_exp "$(git -C "$dep" remote get-url origin)" = "$PWD/origin"
  against_fresh LAKE_RESIDENT_ENV_IGNORE=LAKE_PKG_URL_MAP "LAKE_PKG_URL_MAP={\"gitDep\":\"$PWD/mirror\"}" -- observe
  both_exit 0
  same_builder
  test_exp "$(git -C "$FRESH/.lake/packages/gitDep" remote get-url origin)" = "$PWD/mirror"
  test_exp "$(git -C "$dep" remote get-url origin)" = "$PWD/mirror"
}

git_check() {
  local event=$1 dep fresh_dep
  enter "loadInputs-git-$event"
  make_git_dep
  first -- observe
  dep=$PWD/.lake/packages/gitDep
  case "$event" in
    head)
      printf 'two\n' > "$dep/data.txt"
      git -C "$dep" -c user.name=test -c user.email=test@example.com add data.txt
      git -C "$dep" -c user.name=test -c user.email=test@example.com commit -qm two
      ;;
    localChanges) printf 'dirty\n' > "$dep/data.txt" ;;
    remoteUrl) git -C "$dep" remote set-url origin "$PWD/not-the-origin" ;;
  esac
  against_fresh -- observe
  both_exit 0
  same_builder
  fresh_dep=$FRESH/.lake/packages/gitDep
  case "$event" in
    head)
      test_exp "$(git -C "$fresh_dep" rev-parse HEAD)" = "$rev"
      test_exp "$(git -C "$dep" rev-parse HEAD)" = "$rev"
      ;;
    localChanges)
      match_text 'repository has local changes' "$FRESH_OUT"
      match_text 'repository has local changes' "$RB_OUT"
      ;;
    remoteUrl)
      test_exp "$(git -C "$fresh_dep" remote get-url origin)" = "$PWD/origin"
      test_exp "$(git -C "$dep" remote get-url origin)" = "$PWD/origin"
      ;;
  esac
}
case_loadInputs-git-head() { git_check head; }
case_loadInputs-git-localChanges() { git_check localChanges; }
case_loadInputs-git-remoteUrl() { git_check remoteUrl; }

# Only remoteExec?.log changes (ignored in the environment key): same load, new log destination.
# Use the repository's real fake bridge fixture, rather than a second protocol implementation.
case_lakeEnvBuildOnly() {
  enter lakeEnvBuildOnly
  SYSROOT=$(timeout 30 "$LAKE" env printenv LEAN_SYSROOT)
  remote_env=(LAKE_RESIDENT_ENV_IGNORE=LAKE_REMOTE_EXEC_LOG LAKE_REMOTE_EXEC=grpc://fake \
    "LAKE_REMOTE_EXEC_CLIENT=$RESIDENT_TEST_DIR/../remoteExec/fake_lean_remote.py" \
    LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000001 \
    "LAKE_REMOTE_EXEC_SYSROOT=$SYSROOT" "FAKE_CAS=$PWD/cas" "FAKE_LOG=$PWD/fake.log")
  first "${remote_env[@]}" "LAKE_REMOTE_EXEC_LOG=$PWD/service-a.jsonl" -- P
  lines_before=$(wc -l < service-a.jsonl)
  build "${remote_env[@]}" "LAKE_REMOTE_EXEC_LOG=$PWD/service-b.jsonl" -- P
  want_exit 0
  same_builder
  test_exp "$(wc -l < service-a.jsonl)" = "$lines_before"
  jq -es 'any(.[]; .target == "P" and .kind == "lean")' service-b.jsonl >/dev/null
}

# idle + root file identity changes: timer exits within its 1 s polling interval (S2).
root_change() {
  local input=$1
  enter "${input}Change"
  if [ "$input" = toolchain ]; then
    timeout 30 "$LAKE" env printenv ELAN_TOOLCHAIN > toolchain-value
    mv toolchain-value lean-toolchain
  fi
  first -- observe
  case "$input" in
    lakefile) file=lakefile.lean ;;
    manifest) file=lake-manifest.json ;;
    toolchain) file=lean-toolchain ;;
  esac
  replace_identity "$file"
  if [ "$RESIDENT_OFF" = 0 ]; then wait_input_exit "$OLD_BUILDER"; fi
  build -- observe
  want_exit 0
  new_builder
}
case_lakefileChange() { root_change lakefile; }
case_manifestChange() { root_change manifest; }
case_toolchainChange() { root_change toolchain; }

case_lakefileChange-toml() {
  enter lakefileChange-toml
  rm lakefile.lean
  printf 'name = "residentKey"\n[[lean_lib]]\nname = "P"\n' > lakefile.toml
  first -- P
  replace_identity lakefile.toml
  if [ "$RESIDENT_OFF" = 0 ]; then wait_input_exit "$OLD_BUILDER"; fi
  build -- P
  want_exit 0
  new_builder
}

# building + another environment: request an exit, finish the first build, then replace the process.
case_envChangeWhileBusy() {
  [ "$RESIDENT_OFF" = 0 ] || return 0
  enter envChangeWhileBusy
  start_build RESIDENT_KEY_VALUE=one -- hold
  first_client=$RB_PID
  test_cmd poll 60 test -f started
  recs=("$LAKE_RESIDENT_DIR"/*.json)
  OLD_BUILDER=$(jq -r --arg root "$PWD" 'select(.workspace == $root and .state == "building") | .pid' "${recs[@]}")
  test_exp -n "$OLD_BUILDER"
  start_build RESIDENT_KEY_VALUE=two -- observe
  second_client=$RB_PID
  for _ in $(seq 5); do
    test_cmd kill -0 "$second_client"
    test_exp ! -e observed
    sleep 0.1
  done
  test_cmd kill -0 "$OLD_BUILDER"
  test_exp ! -e observed
  touch go
  collect "$first_client"
  want_exit 0
  expect_resident "$first_client"
  test_exp "$(builder_of "$first_client")" = "$OLD_BUILDER"
  collect "$second_client"
  want_exit 0
  RB_PID=$second_client
  new_builder
  test_exp "$(head -n 1 observed)" = two
}

# Changed record protocol format: no resident build is sent (shape table, D4).
case_formatMismatch() {
  [ "$RESIDENT_OFF" = 0 ] || return 0
  enter formatMismatch
  first -- observe
  record=$(record_for "$OLD_BUILDER")
  jq '.format = 2' "$record" > "$record.new"
  mv "$record.new" "$record"
  build -- observe
  want_exit 0
  expect_local "$RB_PID" unreachable
}

# S2's build options take effect per invocation, not the first build's options.
case_optionChange() {
  enter optionChange
  first -- warn
  match_text resident-key-warning "$RB_OUT"
  build -- --wfail warn
  want_exit 1
  same_builder
  match_text resident-key-warning "$RB_OUT"
  build -- warn
  want_exit 0
  same_builder
}

case_reconfigure() {
  enter reconfigure
  first -- -R -Kmarker=one configured
  test_exp "$(cat configured)" = one
  against_fresh -- -R -Kmarker=two configured
  both_exit 0
  same_builder
  same_value configured two
}

# D5: the test's own LAKE_RESIDENT=0 command must really fall back, even with a live process.
case_offSetting() {
  enter offSetting
  first -- observe
  build LAKE_RESIDENT=0 -- observe
  want_exit 0
  expect_local "$RB_PID" off
  if [ "$RESIDENT_OFF" = 0 ]; then test_cmd kill -0 "$OLD_BUILDER"; fi
}

run_cases envChange envChange-lakeSetting limitsChange limitsChange-signals ignoredVar

# Co-locate lean so Lake discovers the copy's lib/, but keep the actual Lean sysroot unchanged.
# work/ has no lakefile, so this `lake env` loads no workspace (a selected case may start in the test's directory).
LEAN_SYSROOT=$(cd "$WORK" && timeout 30 "$LAKE" env printenv LEAN_SYSROOT)
export LEAN_SYSROOT LAKE_OVERRIDE_LEAN=true
copy_lake "$WORK/lake-a"
copy_lake "$WORK/lake-b"

run_cases otherLakeBuild lakeBuildChangeRace lakeBuildChange \
  loadInputs-leanDep-lakefile loadInputs-tomlDep-lakefile loadInputs-lakefileOlean loadInputs-lakefileTrace \
  loadInputs-packageOverrides loadInputs-lakeConfig loadInputs-packagesFile loadInputs-packagesOption \
  loadInputs-configFileOption loadInputs-R loadInputs-update loadInputs-lakeEnv \
  loadInputs-git-head loadInputs-git-localChanges loadInputs-git-remoteUrl \
  lakeEnvBuildOnly lakefileChange manifestChange toolchainChange lakefileChange-toml envChangeWhileBusy \
  formatMismatch optionChange reconfigure offSetting

if [ -n "$ONLY_CASE" ] && [ "$RAN_CASES" = 0 ]; then fail "RESIDENT_KEY_CASES names no case of this test: $ONLY_CASE"; fi

resident_end
