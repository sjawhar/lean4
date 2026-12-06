#!/usr/bin/env bash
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

# Fixtures captured by the plan's commands, not synthetic /proc output:
# limits{,-fsize}-{gvisor,runc}.txt: cat /proc/self/limits, also under ulimit -f 1000.
# status{,-xfsz}-{gvisor,runc}.txt: cat /proc/self/status, also under trap '' XFSZ.
# maps-{release,static}-gvisor.txt: cat /proc/<lake-pid>/maps during lake env sleep 30.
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
reloaded() {
  want_exit 0
  same_builder
  if [ "$RESIDENT_OFF" = 0 ]; then test_exp "$(rfield "$RB_PID" reloaded)" = true; fi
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

# idle + another environment: terminate the old process and inherit the new values (S2).
enter envChange
first RESIDENT_KEY_VALUE=one -- observe
build RESIDENT_KEY_VALUE=two -- observe
want_exit 0
new_builder
test_exp "$(head -n 1 observed)" = two

enter envChange-lakeSetting
first LAKE_USAGE_CUTOFF=0 -- P
build LAKE_USAGE_CUTOFF=1 -- P
want_exit 0
new_builder

# idle + changed /proc/self/limits (D2 condition 4). The wrapper execs Lake, preserving RB_PID.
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

# The key includes SigIgn only where the kernel provides it (runc, but not gVisor).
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

# idle + PI_TOOL_CALL_ID (built-in ignore) or an explicitly ignored name: reuse, but apply values.
enter ignoredVar
first RESIDENT_KEY_VALUE=stable PI_TOOL_CALL_ID=first RESIDENT_IGNORED=one LAKE_RESIDENT_ENV_IGNORE=RESIDENT_IGNORED -- observe
build RESIDENT_KEY_VALUE=stable PI_TOOL_CALL_ID=second RESIDENT_IGNORED=two LAKE_RESIDENT_ENV_IGNORE=RESIDENT_IGNORED -- observe
want_exit 0
same_builder
test_exp "$(cat observed)" = $'stable\nsecond\ntwo'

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
# Co-locate lean so Lake discovers the copy's lib/, but keep the actual Lean sysroot unchanged.
LEAN_SYSROOT=$(timeout 30 "$LAKE" env printenv LEAN_SYSROOT)
export LEAN_SYSROOT LAKE_OVERRIDE_LEAN=true
copy_lake "$WORK/lake-a"
copy_lake "$WORK/lake-b"

# idle + different executable paths: leave the first process alone, build locally (S1, D4).
enter otherLakeBuild
LAKE=$WORK/lake-a/bin/lake
first -- observe
LAKE=$WORK/lake-b/bin/lake
build -- observe
LAKE=$ORIGINAL_LAKE
want_exit 0
expect_local "$RB_PID" other-lake-build
if [ "$RESIDENT_OFF" = 0 ]; then test_cmd kill -0 "$OLD_BUILDER"; fi

# idle + same paths, changed ctime: start a new process, never other-lake-build.
# Start the client immediately after ln so it also exercises the client side of the 1 s timer race.
enter lakeBuildChangeRace
LAKE=$WORK/lake-a/bin/lake
first -- observe
ln "$WORK/lake-a/bin/lake" "$WORK/lake-a/bin/ctime-link"
build -- observe
LAKE=$ORIGINAL_LAKE
want_exit 0
new_builder
rm "$WORK/lake-a/bin/ctime-link"

# idle + mapped executable identity change: the timer exits before any next build (S2).
if [ "$RESIDENT_OFF" = 0 ]; then
  enter lakeBuildChange
  LAKE=$WORK/lake-a/bin/lake
  first -- observe
  touch "$WORK/lake-a/bin/lake"
  wait_input_exit "$OLD_BUILDER"
  build -- observe
  LAKE=$ORIGINAL_LAKE
  want_exit 0
  new_builder
fi

# Each loadInputs-* case changes one input named by the state table or "The load" (S1).
for dep in leanDep tomlDep; do
  enter "loadInputs-$dep-lakefile"
  first -- observe
  if [ "$dep" = leanDep ]; then file=$dep/lakefile.lean; else file=$dep/lakefile.toml; fi
  printf '\n' >> "$file"
  build -- observe
  reloaded
done

enter loadInputs-lakefileOlean
first -- observe
# Another fresh Lake writes config oleans, not a resident build and not LAKE_RESIDENT=0.
timeout 60 "$LAKE" -R resolve-deps > resolve.out 2>&1
build -- observe
reloaded

enter loadInputs-lakefileTrace
first -- observe
traces=(.lake/config/*/lakefile.olean.trace)
test_exp -f "${traces[0]}"
replace_identity "${traces[0]}"
build -- observe
reloaded

enter loadInputs-dependencyManifest
first -- observe
printf '{"version":"1.3.0","name":"leanDep","lakeDir":".lake","packagesDir":".lake/packages","packages":[]}\n' > leanDep/lake-manifest.json
build -- observe
reloaded

enter loadInputs-packageOverrides
first -- observe
printf '{"version":"1.3.0","packages":[]}\n' > .lake/package-overrides.json
build -- observe
reloaded

enter loadInputs-lakeConfig
printf '# first system configuration\n' > settings.toml
first LAKE_CONFIG="$PWD/settings.toml" -- observe
printf '# second system configuration\n' > settings.toml
build LAKE_CONFIG="$PWD/settings.toml" -- observe
reloaded

enter loadInputs-packagesFile
printf '{"version":"1.3.0","packages":[]}\n' > packages.json
first -- --packages packages.json observe
replace_identity packages.json
build -- --packages packages.json observe
reloaded

enter loadInputs-packagesOption
printf '{"version":"1.3.0","packages":[]}\n' > packages.json
first -- observe
build -- --packages packages.json observe
reloaded

enter loadInputs-configFileOption
cp lakefile.lean alternate.lean
first -- observe
build -- -f alternate.lean observe
reloaded

enter loadInputs-directoryOption
first -- observe
build -- -d . observe
reloaded

enter loadInputs-keepToolchain
first -- observe
build -- --keep-toolchain observe
reloaded

enter loadInputs-K
first -- observe
build -- -Kunused=changed observe
reloaded

enter loadInputs-R
first -- observe
build -- -R observe
reloaded
# -R is an event, not just a different option value: repeated -R still reloads.
build -- -R observe
reloaded

enter loadInputs-update
first -- observe
build -- --update observe
reloaded
build -- --update observe
reloaded

# A load-only Lake.Env field changes without changing the environment key.
enter loadInputs-lakeEnv
mkdir lean-path-a lean-path-b
first LAKE_RESIDENT_ENV_IGNORE=LEAN_PATH LEAN_PATH="$PWD/lean-path-a${LEAN_PATH:+:$LEAN_PATH}" -- observe
build LAKE_RESIDENT_ENV_IGNORE=LEAN_PATH LEAN_PATH="$PWD/lean-path-b${LEAN_PATH:+:$LEAN_PATH}" -- observe
reloaded

# Each git check has its own case. Git work stays under work/ and uses no network.
# The only commits here are fixture history in newly made, disposable repositories.
make_git_dep() {
  mkdir -p origin
  printf 'name = "gitDep"\n' > origin/lakefile.toml
  printf 'one\n' > origin/data.txt
  git -C origin init -q
  git -C origin -c user.name=test -c user.email=test@example.com add .
  git -C origin -c user.name=test -c user.email=test@example.com commit -qm one
  rev=$(git -C origin rev-parse HEAD)
  printf '\nrequire gitDep from git "%s" @ "%s"\n' "$PWD/origin" "$rev" >> lakefile.lean
}
for event in head localChanges remoteUrl; do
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
  build -- observe
  reloaded
  case "$event" in
    head) test_exp "$(git -C "$dep" rev-parse HEAD)" = "$rev" ;;
    localChanges) match_text 'repository has local changes' "$RB_OUT" ;;
    remoteUrl) test_exp "$(git -C "$dep" remote get-url origin)" = "$PWD/origin" ;;
  esac
done

# Only remoteExec?.log changes (ignored in the environment key): same load, new log destination.
# Use the repository's real fake bridge fixture, rather than a second protocol implementation.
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
if [ "$RESIDENT_OFF" = 0 ]; then test_exp "$(rfield "$RB_PID" reloaded)" = false; fi
test_exp "$(wc -l < service-a.jsonl)" = "$lines_before"
jq -es 'any(.[]; .target == "P" and .kind == "lean")' service-b.jsonl >/dev/null

# idle + root file identity changes: timer exits within its 1 s polling interval (S2).
for input in lakefile manifest toolchain; do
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
done

enter lakefileChange-toml
rm lakefile.lean
printf 'name = "residentKey"\n[[lean_lib]]\nname = "P"\n' > lakefile.toml
first -- P
replace_identity lakefile.toml
if [ "$RESIDENT_OFF" = 0 ]; then wait_input_exit "$OLD_BUILDER"; fi
build -- P
want_exit 0
new_builder

# building + another environment: request an exit, finish the first build, then replace the process.
if [ "$RESIDENT_OFF" = 0 ]; then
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
fi

# Changed record protocol format: no resident build is sent (shape table, D4).
if [ "$RESIDENT_OFF" = 0 ]; then
  enter formatMismatch
  first -- observe
  record=$(record_for "$OLD_BUILDER")
  jq '.format = 2' "$record" > "$record.new"
  mv "$record.new" "$record"
  build -- observe
  want_exit 0
  expect_local "$RB_PID" unreachable
fi

# S2's build options take effect per invocation, not the first build's options.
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

enter reconfigure
first -- -R -Kmarker=one configured
test_exp "$(cat configured)" = one
build -- -R -Kmarker=two configured
reloaded
test_exp "$(cat configured)" = two

# D5: the test's own LAKE_RESIDENT=0 command must really fall back, even with a live process.
enter offSetting
first -- observe
build LAKE_RESIDENT=0 -- observe
want_exit 0
expect_local "$RB_PID" off
if [ "$RESIDENT_OFF" = 0 ]; then test_cmd kill -0 "$OLD_BUILDER"; fi

resident_end
