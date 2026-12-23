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

# The process and its record are read from Linux's /proc
if [ "$UNAME" != Linux ]; then
  echo "Skipping test: the resident Lake process is read through Linux's /proc"
  exit 0
fi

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

# wait_input_exit PID: process PID exits within 1 s of a change of an input. Its timer reads the inputs only while it is
# idle, which it is once it has freed what its last build held: a case waits for that (`wait_idle`) before the change.
wait_input_exit() {
  poll 1 not_running "$1" || not_running "$1" || fail "resident $1 survived a changed input for 1 s"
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
  if resident_on; then
    test_exp "$(builder_of "$RB_PID")" = "$OLD_BUILDER"
    test_exp "$(rfield "$RB_PID" newProcess)" = false
  fi
}
new_builder() {
  expect_resident "$RB_PID"
  if resident_on; then
    test_exp "$(builder_of "$RB_PID")" != "$OLD_BUILDER"
    test_exp "$(rfield "$RB_PID" newProcess)" = true
    wait_gone "$OLD_BUILDER" 5
  fi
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

# idle + another environment: terminate the old process and inherit the new values.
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

# idle + changed /proc/self/limits. The wrapper execs Lake, preserving RB_PID. Its note of the retire names the limits
# alone (`keyParts`).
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
  if resident_on; then
    grep -Eq '^Max file size[[:space:]]+1024000[[:space:]]+1024000[[:space:]]+bytes' \
      "/proc/$(builder_of "$RB_PID")/limits"
    retired_by "$RB_PID" "$OLD_BUILDER" '.why == "other-key" and .keyParts.parts == ["limits"]
      and .keyParts.envDiffer == [] and .keyParts.envAdded == [] and .keyParts.envMissing == []'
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
  if resident_on && grep -q '^SigIgn:' /proc/self/status; then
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

# idle + different executable paths: leave the first process alone, build locally.
case_otherLakeBuild() {
  enter otherLakeBuild
  LAKE=$WORK/lake-a/bin/lake
  first -- observe
  LAKE=$WORK/lake-b/bin/lake
  build -- observe
  LAKE=$ORIGINAL_LAKE
  want_exit 0
  expect_local "$RB_PID" other-lake-build
  if resident_on; then test_cmd kill -0 "$OLD_BUILDER"; fi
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

# idle + mapped executable identity change: the timer exits before any next build.
case_lakeBuildChange() {
  resident_on || return 0
  enter lakeBuildChange
  LAKE=$WORK/lake-a/bin/lake
  first -- observe
  wait_idle "$OLD_BUILDER"
  touch "$WORK/lake-a/bin/lake"
  wait_input_exit "$OLD_BUILDER"
  build -- observe
  LAKE=$ORIGINAL_LAKE
  want_exit 0
  new_builder
}

# Each loadInputs-* case changes one input of the load that neither the key nor the root's lakefile, manifest or
# toolchain covers, so that the result changes: the case's process gives the result of a fresh Lake on the same
# changed tree.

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

# A read-only input of the load that the load makes after it has read it: leanDep's changed lakefile, which the load
# elaborates after it read the package overrides, writes them, to load leanDep from leanDepAlt. That load's record holds
# them absent, so the next build loads again, in the same process (`reloaded_same`), as a fresh Lake reads them.
# No lakefile here is a `module`, so that leanDepAlt's gives no second imports array (`newArray`).
case_loadInputs-overridesDuringLoad() {
  enter loadInputs-overridesDuringLoad
  dep_info
  sed -e '/^module$/d' -e '/^public section$/d' lakefile.lean > lakefile.lean.new
  mv lakefile.lean.new lakefile.lean
  plain_dep leanDep one
  cp -r leanDep leanDepAlt
  plain_dep leanDepAlt alt
  override_lean_dep > overrides.json
  first -- depInfo
  test_exp "$(cat depInfo)" = 'one one'
  cat > leanDep/lakefile.lean.new <<'EOF'
import Lake
open System Lake DSL

package leanDep where
  description := "two"

-- Where the root has no package overrides, writes its overrides.json as them
def writeOverrides : Unit := run_io do
  let root := __dir__ / ".."
  let file := root / ".lake" / "package-overrides.json"
  unless ← file.pathExists do
    IO.FS.writeFile file (← IO.FS.readFile (root / "overrides.json"))
EOF
  mv leanDep/lakefile.lean.new leanDep/lakefile.lean
  build -- depInfo
  want_exit 0
  same_builder
  test_exp "$(cat depInfo)" = 'two one'
  test_exp -f .lake/package-overrides.json
  against_fresh -- depInfo
  both_exit 0
  test_exp "$(cat "$FRESH/depInfo")" = 'alt one'
  [ "$(cat depInfo)" = 'alt one' ] || fail "loadInputs-overridesDuringLoad: the build after a load that made the" \
    "package overrides after it read them wrote depInfo '$(cat depInfo)', a fresh Lake 'alt one'"
  reloaded_same
}

# Package overrides present before a workspace's first build, which finds no root manifest: that load updates the
# dependencies and writes the manifest, reading no overrides (`loadWorkspace`), while a fresh Lake's next load reads
# the manifest and applies them. So the second build must build leanDep from leanDepAlt, as a fresh Lake's second
# build does.
case_loadInputs-overridesNoManifest() {
  enter loadInputs-overridesNoManifest
  dep_info
  alt_dep
  mkdir -p .lake
  override_lean_dep > .lake/package-overrides.json
  test_exp ! -e lake-manifest.json
  first -- depInfo
  test_exp "$(cat depInfo)" = 'one one'
  against_fresh -- depInfo
  both_exit 0
  test_exp "$(cat "$FRESH/depInfo")" = 'alt one'
  [ "$(cat depInfo)" = 'alt one' ] || fail "loadInputs-overridesNoManifest: the second build after a first load that" \
    "found no manifest and read no package overrides wrote depInfo '$(cat depInfo)', a fresh Lake 'alt one'"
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

# The --packages file changes after the build's command line was read, before its load (held at the load,
# LAKE_RESIDENT_HOLD_LOAD): the load applies the entries that the command line's read gave, so the next build loads
# again, in the same process (`reloaded_same`), as a fresh Lake reads the changed file. The held build is the second
# load, once the root has a manifest: a load with none reads no --packages file and is not kept where that file names a
# package. With the process off, the build runs before the change.
case_loadInputs-packagesFileDuringParse() {
  local hold client
  enter loadInputs-packagesFileDuringParse
  dep_info
  alt_dep
  hold=LAKE_RESIDENT_HOLD_LOAD=$PWD/load.go
  GATES+=("$PWD/load.go")
  touch load.go
  printf '{"version":"1.3.0","packages":[]}\n' > packages.json
  first "$hold" -- --packages packages.json depInfo
  test_exp "$(cat depInfo)" = 'one one'
  rm -f load.go load.go.held
  # The same entries under a new identity: the next build loads again
  replace_identity packages.json
  start_build "$hold" -- --packages packages.json depInfo
  client=$RB_PID
  if resident_on; then
    poll 60 test -e load.go.held || fail "$CASE: the build reached no load hold within 60 s"
  else
    collect "$client"
  fi
  override_lean_dep > packages.json.new
  mv packages.json.new packages.json
  touch load.go
  if resident_on; then collect "$client"; fi
  want_exit 0
  same_builder
  test_exp "$(cat depInfo)" = 'one one'
  against_fresh "$hold" -- --packages packages.json depInfo
  both_exit 0
  test_exp "$(cat "$FRESH/depInfo")" = 'alt one'
  [ "$(cat depInfo)" = 'alt one' ] || fail "$CASE: the build after a load whose --packages file changed after the" \
    "command line's read wrote depInfo '$(cat depInfo)', a fresh Lake 'alt one'"
  reloaded_same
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

# A dependency whose entry names its configuration with no extension (a package overrides entry with no `configFile`)
# loads its lakefile.lean before its lakefile.toml: one written beside tomlDep's lakefile.toml after a build makes the
# next build load it, as a fresh Lake does.
case_loadInputs-depConfigChoice() {
  enter loadInputs-depConfigChoice
  dep_info
  first -- depInfo
  test_exp "$(cat depInfo)" = 'one one'
  printf '{"version":"1.3.0","packages":[{"type":"path","scope":"","name":"tomlDep","inherited":false,%s}]}\n' \
    '"dir":"./tomlDep"' > .lake/package-overrides.json
  build -- depInfo
  want_exit 0
  same_builder
  test_exp "$(cat depInfo)" = 'one one'
  printf 'module\nimport Lake\nopen Lake DSL\n\npublic section\n\npackage tomlDep where\n  description := "lean"\n' \
    > tomlDep/lakefile.lean
  against_fresh -- depInfo
  both_exit 0
  test_exp "$(cat "$FRESH/depInfo")" = 'one lean'
  [ "$(cat depInfo)" = 'one lean' ] || fail "$CASE: after lakefile.lean was written beside the lakefile.toml of a" \
    "dependency whose entry names no configuration file, the build wrote depInfo '$(cat depInfo)', a fresh Lake" \
    "'one lean'"
  same_builder
}

# A dependency whose package overrides entry names its configuration with no extension, and whose directory under
# .lake/packages the first build makes with only lakefile.toml: it clones gitDep (`git`) or copies tomlDep (`path` with
# `copy`). A lakefile.lean written there after that build makes the next build load it, as a fresh Lake does. Its
# `module` header gives the root's imports array, which the process holds, so it loads in the same process
# (`reloaded_same`).
# made_dep_choice NAME FIELDS: the root manifest, then a package overrides entry of NAME with the fields FIELDS and no
# `configFile`; the target depConfig writes the configuration file that the loaded NAME was read from
made_dep_choice() {
  local dir=.lake/packages/$1
  cat >> lakefile.lean <<EOF

target depConfig pkg : Unit := Job.async do
  let some dep ← findPackageByName? \`$1 | error "residentKey: no $1"
  IO.FS.writeFile (pkg.dir / "depConfig") dep.relConfigFile.toString
EOF
  timeout 60 "$LAKE" resolve-deps > resolve.out 2>&1 || { cat resolve.out; fail "resolve-deps failed"; }
  rm -rf "$dir"
  printf '{"version":"1.3.0","packages":[{"scope":"","name":"%s","inherited":false,%s}]}\n' "$1" "$2" \
    > .lake/package-overrides.json
  first -- depConfig
  test_exp "$(cat depConfig)" = lakefile.toml
  test_exp ! -e "$dir/lakefile.lean"
  printf 'module\nimport Lake\nopen Lake DSL\n\npublic section\n\npackage %s\n' "$1" > "$dir/lakefile.lean"
  against_fresh -- depConfig
  both_exit 0
  test_exp "$(cat "$FRESH/depConfig")" = lakefile.lean
  [ "$(cat depConfig)" = lakefile.lean ] || fail "$CASE: after lakefile.lean was written into the directory that the" \
    "first build made for $1, whose entry names no configuration file, the build read $(cat depConfig), a fresh" \
    "Lake lakefile.lean"
  reloaded_same
}
case_loadInputs-clonedDepConfigChoice() {
  local rev
  enter loadInputs-clonedDepConfigChoice
  make_git_dep
  made_dep_choice gitDep "\"type\":\"git\",\"url\":\"$PWD/origin\",\"rev\":\"$rev\""
}
case_loadInputs-copiedDepConfigChoice() {
  enter loadInputs-copiedDepConfigChoice
  made_dep_choice tomlDep '"type":"path","dir":"./tomlDep","copy":true'
}

# A `git` dependency whose package overrides entry names a branch, not a commit id, as its revision: each load fetches
# that branch (`materializeGitRepo`). After the first build, origin's branch gains a commit, and the next build must
# check that commit out and build it, as a fresh Lake does. The entry names gitDep's configuration file, so that only
# its revision differs from the root manifest's entry.
case_loadInputs-movingRev() {
  local rev
  enter loadInputs-movingRev
  make_git_dep resident
  cat >> lakefile.lean <<'EOF'

target depData pkg : Unit := Job.async do
  let some dep ← findPackageByName? `gitDep | error "residentKey: no gitDep"
  IO.FS.writeFile (pkg.dir / "depData") (← IO.FS.readFile (dep.dir / "data.txt"))
EOF
  timeout 60 "$LAKE" resolve-deps > resolve.out 2>&1 || { cat resolve.out; fail "resolve-deps failed"; }
  printf '{"version":"1.3.0","packages":[{"type":"git","scope":"","name":"gitDep","inherited":false,%s}]}\n' \
    "\"url\":\"$PWD/origin\",\"rev\":\"resident\",\"configFile\":\"lakefile.toml\"" > .lake/package-overrides.json
  first -- depData
  test_exp "$(cat depData)" = one
  commit_origin two
  against_fresh -- depData
  both_exit 0
  test_exp "$(cat "$FRESH/depData")" = two
  test_exp "$(git -C "$FRESH/.lake/packages/gitDep" rev-parse HEAD)" = "$(git -C origin rev-parse HEAD)"
  [ "$(cat depData)" = two ] || fail "$CASE: after the branch that the package overrides name as gitDep's revision" \
    "gained a commit, the build read depData '$(cat depData)', a fresh Lake 'two' from that commit"
  test_exp "$(git -C .lake/packages/gitDep rev-parse HEAD)" = "$(git -C origin rev-parse HEAD)"
  expect_resident "$RB_PID"
}

# The root's lakefile imports Helper, a module of the case's own on LEAN_PATH (mods/), which imports Inner; the target
# configured writes Helper's value, which is Inner's. Each part replaces Inner's .olean alone, with a new value, while
# Helper's stays: the next build must write the new value, as a fresh Lake does, which imports the lakefile's .olean
# over the modules there now. `noinline` keeps each value a call into the module that defines it.
# imported_inner DIR TEXT: compiles Inner, whose innerValue gives TEXT, and renames its .olean into DIR
imported_inner() {
  local tmp
  tmp=$(mktemp -d "$PWD/inner.XXXXXX")
  printf '@[noinline] def innerValue (_ : Unit) : String := "%s"\n' "$2" > "$tmp/Inner.lean"
  (cd "$WORK" && timeout 60 "$LAKE" env lean -R "$tmp" -o "$tmp/Inner.olean" "$tmp/Inner.lean") \
    > "$tmp/lean.out" 2>&1 || { cat "$tmp/lean.out"; fail "$CASE: the module Inner did not compile"; }
  mkdir -p "$1"
  mv "$tmp/Inner.olean" "$1/"
}
# imported_module_root: the root lakefile, which imports Helper, and mods/ with Inner, of value `one`, and Helper
imported_module_root() {
  local mods=$PWD/mods
  cat > lakefile.lean <<'EOF'
import Lake
import Helper
open Lake DSL

package residentKey

target configured pkg : Unit := Job.async do
  IO.FS.writeFile (pkg.dir / "configured") (helperValue ())
EOF
  imported_inner "$mods" one
  printf 'import Inner\n\n@[noinline] def helperValue (_ : Unit) : String := innerValue ()\n' > "$mods/Helper.lean"
  (cd "$WORK" && LEAN_PATH=$mods timeout 60 "$LAKE" env lean -R "$mods" -o "$mods/Helper.olean" "$mods/Helper.lean") \
    > helper.out 2>&1 || { cat helper.out; fail "$CASE: the module Helper did not compile"; }
}
# imported_module_result PART [NAME=VALUE ...]: `against_fresh` with these settings after PART: both builds exit 0 and
# the fresh one writes `two`; where the case's build wrote another value, adds PART to DIFFERED and returns 1
imported_module_result() {
  local part=$1
  shift
  against_fresh "$@" "LEAN_PATH=$PWD/mods" -- configured
  both_exit 0
  test_exp "$(cat "$FRESH/configured")" = two
  expect_resident "$RB_PID"
  [ "$(cat configured)" = two ] && return
  DIFFERED+=("$part, the build wrote configured '$(cat configured)', a fresh Lake 'two';")
  return 1
}
# Part 1 first builds with nothing changed: the process reuses the kept workspace, whose record holds the imported
# modules. It then replaces Inner's .olean between two builds. Part 2, in a workspace of its own, replaces it while the
# load is held after its import has read it (the second point of LAKE_RESIDENT_HOLD_LOAD, `<file>.import`): the
# workspace that the load keeps holds the old Inner. Each load writes the first point's line in load.go.held, which
# counts them. With the process off, part 2's first build runs before the replace. The case collects each part's
# difference from a fresh Lake, so that one run shows both.
case_loadInputs-importedModule() {
  local client hold DIFFERED=()
  enter loadInputs-importedModule
  imported_module_root
  # The load records a module written less than 2 s before its import as changed (`Server.changeStepMs`)
  sleep 2.1
  first "LEAN_PATH=$PWD/mods" -- configured
  test_exp "$(cat configured)" = one
  build "LEAN_PATH=$PWD/mods" -- configured
  want_exit 0
  same_builder
  if resident_on; then
    [ "$(rfield "$RB_PID" reloaded)" = false ] || fail "$CASE: a build with nothing changed after a load that imported" \
      "Helper and Inner loaded the workspace again"
  fi
  imported_inner mods two
  imported_module_result "after Inner's .olean was replaced between two builds" || true
  stop_residents
  mkdir held
  cd held
  imported_module_root
  hold=LAKE_RESIDENT_HOLD_LOAD=$PWD/load.go
  GATES+=("$PWD/load.go" "$PWD/load.go.import.go")
  touch load.go load.go.import
  start_build "$hold" "LEAN_PATH=$PWD/mods" -- configured
  client=$RB_PID
  if resident_on; then
    poll 60 test -e load.go.import.held || fail "$CASE: the load reached no hold after its import within 60 s"
  else
    collect "$client"
  fi
  imported_inner mods two
  touch load.go.import.go
  if resident_on; then collect "$client"; fi
  want_exit 0
  expect_resident "$RB_PID"
  test_exp "$(cat configured)" = one
  rm load.go.import
  if imported_module_result "after Inner's .olean was replaced in the load, once its import had read it" "$hold" &&
    resident_on; then
    test_exp "$(wc -l < load.go.held)" = 2
  fi
  cd ..
  [ ${#DIFFERED[@]} = 0 ] || fail "$CASE: ${DIFFERED[*]}"
}

# root_lakefile LIB: a root lakefile.lean of package residentKey with the library LIB and the target configured, which
# writes `lean`
root_lakefile() {
  printf 'import Lake\nopen Lake DSL\n\npackage residentKey\n\ntarget configured pkg : Unit := Job.async do\n'
  printf '  IO.FS.writeFile (pkg.dir / "configured") "lean"\n\nlean_lib %s\n' "$1"
}
# lean_root_result CASE WHEN: the last build, after lakefile.lean was written beside the root's lakefile.toml WHEN,
# built configured from it, as the fresh build did
lean_root_result() {
  test_exp "$FRESH_EXIT" = 0
  test_exp "$(cat "$FRESH/configured")" = lean
  if [ "$RB_EXIT" != 0 ] || [ "$(cat configured 2>/dev/null)" != lean ]; then
    cat "$RB_OUT"
    fail "$1: after lakefile.lean was written beside the root's lakefile.toml $2, the next build exited $RB_EXIT and" \
      "wrote configured '$(cat configured 2>/dev/null)', a fresh Lake exited 0 and wrote 'lean'"
  fi
}

# A root with only lakefile.toml, beside which lakefile.lean is written during a build: its module Held waits for `go`
# once it has written `started`. The next build loads lakefile.lean, as a fresh Lake does.
case_loadInputs-rootLakefileDuringBuild() {
  local client
  enter loadInputs-rootLakefileDuringBuild
  rm lakefile.lean
  printf 'name = "residentKey"\n[[lean_lib]]\nname = "Held"\n' > lakefile.toml
  cat > Held.lean <<'EOF'
#eval show IO Unit from do
  IO.FS.writeFile ("started" : System.FilePath) ""
  for _ in [0:1200] do
    if ← ("go" : System.FilePath).pathExists then return
    IO.sleep 50
  throw <| IO.userError "residentKey: Held timed out"
EOF
  start_build -- Held
  client=$RB_PID
  poll 60 test -e started || fail "loadInputs-rootLakefileDuringBuild: module Held did not start within 60 s"
  root_lakefile Held > lakefile.lean
  touch go
  collect "$client"
  want_exit 0
  expect_resident "$RB_PID"
  OLD_BUILDER=$(builder_of "$RB_PID")
  against_fresh -- configured
  lean_root_result loadInputs-rootLakefileDuringBuild 'during a build'
  same_builder
}

# The same root, which requires leanDep, beside which leanDep's lakefile writes lakefile.lean while the load elaborates
# it: that load's record holds it absent, so the next build loads it in the same process (`reloaded_same`), as a fresh
# Lake does.
case_loadInputs-rootLakefileDuringLoad() {
  enter loadInputs-rootLakefileDuringLoad
  rm lakefile.lean
  printf 'name = "residentKey"\n[[require]]\nname = "leanDep"\npath = "leanDep"\n[[lean_lib]]\nname = "P"\n' \
    > lakefile.toml
  root_lakefile P > lakefile.lean.next
  cat > leanDep/lakefile.lean.new <<'EOF'
import Lake
open System Lake DSL

package leanDep

-- Where the root has no lakefile.lean, writes its lakefile.lean.next as it
def writeRootLakefile : Unit := run_io do
  let root := __dir__ / ".."
  unless ← (root / "lakefile.lean").pathExists do
    IO.FS.writeFile (root / "lakefile.lean") (← IO.FS.readFile (root / "lakefile.lean.next"))
EOF
  mv leanDep/lakefile.lean.new leanDep/lakefile.lean
  first -- P
  test_exp -f lakefile.lean
  against_fresh -- configured
  lean_root_result loadInputs-rootLakefileDuringLoad 'during the load'
  reloaded_same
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

# --update loads again at each build that gives it: each takes the newest commit of the required branch. Such a load can
# fetch lakefiles that the process never read, so the process hands each such build to a fresh one (`handed_over`).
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
    handed_over 1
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

# The configuration import: a process that has imported Lake's configuration environment hands a build
# whose load could import it again to a fresh process before the load (a `mismatch` frame with part `configImport`), as
# an import after a process's first copies every `.olean` that it reads; a process whose load imported twice ends after
# its build, whose `exit` frame gives its peak resident size (`peakKiB`). Each case reads the log line's import fields.
# import_fields IMPORTS HANDOVER: the last build's line gives `configImports` IMPORTS (any where empty),
# `handoverImports` HANDOVER (null: no handover, with `handover` null; else `handover` configImport) and
# `missedHandover` false, with the process on
import_fields() {
  local want=configImport
  resident_on || return 0
  if [ -n "$1" ]; then test_exp "$(rfield "$RB_PID" configImports)" = "$1"; fi
  test_exp "$(rfield "$RB_PID" handoverImports)" = "$2"
  if [ "$2" = null ]; then want=null; fi
  test_exp "$(rfield "$RB_PID" handover)" = "$want"
  test_exp "$(rfield "$RB_PID" missedHandover)" = false
}
# handed_over [IMPORTS]: the case's process handed the last build over (`handoverImports` 1) to a fresh process, which
# imported IMPORTS times (any where none is given); OLD_BUILDER becomes the fresh process
handed_over() {
  new_builder
  import_fields "${1:-}" 1
  OLD_BUILDER=$(builder_of "$RB_PID")
}
# reloaded_same: the case's process loaded the last build's workspace again itself (`reloaded`), with no handover
reloaded_same() {
  same_builder
  if resident_on; then test_exp "$(rfield "$RB_PID" reloaded)" = true; fi
  import_fields "" null
}
# same_output: the case's build printed what the fresh build printed, less job times and the fresh tree's path
same_output() {
  test_exp "$(sed -E 's/ \([0-9.]+m?s\)//' "$RB_OUT")" = \
    "$(sed -E -e "s|$FRESH|$PWD|g" -e 's/ \([0-9.]+m?s\)//' "$FRESH_OUT")"
}
# path_build DIR [ARGS]: against_fresh with LEAN_PATH=$PWD/DIR, which the key ignores here; both exit 0
path_build() {
  local dir=$PWD/$1
  shift
  against_fresh LAKE_RESIDENT_ENV_IGNORE=LEAN_PATH "LEAN_PATH=$dir" -- "$@"
  both_exit 0
}
# plain_dep DIR DESCRIPTION: a lakefile of package leanDep in DIR that is no `module`: its `import Lake` is exported,
# which gives another imports array than a `module` lakefile's (`src/Lean/Elab/Import.lean:38`)
plain_dep() {
  printf 'import Lake\nopen Lake DSL\n\npackage leanDep where\n  description := "%s"\n' "$2" > "$1/lakefile.lean.new"
  mv "$1/lakefile.lean.new" "$1/lakefile.lean"
}

# Changes of the search path alone (the `importIdentity` of the same imports); the target searchPath writes the loaded
# workspace's LEAN_PATH.
case_secondImport() {
  enter secondImport
  cat >> lakefile.lean <<'EOF'

target searchPath pkg : Unit := Job.async do
  IO.FS.writeFile (pkg.dir / "searchPath") <| ", ".intercalate <|
    (← getWorkspace).lakeEnv.initLeanPath.map (·.toString)
EOF
  printf 'name = "residentKey"\n[[lean_lib]]\nname = "P"\n' > noLeanConfig.toml
  mkdir path-1 path-2 path-3
  first LAKE_RESIDENT_ENV_IGNORE=LEAN_PATH "LEAN_PATH=$PWD/path-1" -- searchPath
  test_exp "$(cat searchPath)" = "$PWD/path-1"
  import_fields 1 null
  path_build path-2 searchPath
  handed_over 1
  same_output
  same_value searchPath "$PWD/path-2"
  # -R elaborates both lakefiles again under the same identity, with no import
  path_build path-2 -R searchPath
  same_builder
  import_fields 1 null
  same_value searchPath "$PWD/path-2"
  path_build path-1 searchPath
  handed_over 1
  same_output
  same_value searchPath "$PWD/path-1"
  # A TOML root that requires nothing imports nothing: the same process, which drops path-1's environment
  path_build path-3 -f noLeanConfig.toml P
  same_builder
  import_fields 1 null
  path_build path-1 searchPath
  handed_over 1
  same_output
  same_value searchPath "$PWD/path-1"
}

# leanDep's lakefile gains `module` after a build that kept the workspace: its imports array is no longer the root's.
# The fresh process imports both arrays and ends after the build, and so does the next build's.
case_newArray() {
  enter newArray
  dep_info
  sed -e '/^module$/d' -e '/^public section$/d' lakefile.lean > lakefile.lean.new
  mv lakefile.lean.new lakefile.lean
  plain_dep leanDep one
  first -- depInfo
  test_exp "$(cat depInfo)" = 'one one'
  import_fields 1 null
  build -- depInfo
  want_exit 0
  same_builder
  describe leanDep two
  against_fresh -- depInfo
  both_exit 0
  handed_over 2
  same_output
  same_value depInfo 'two one'
  if resident_on; then poll 5 not_running "$OLD_BUILDER" || fail "resident $OLD_BUILDER survived two imports by 5 s"; fi
  against_fresh -- depInfo
  both_exit 0
  new_builder
  import_fields 2 null
  same_value depInfo 'two one'
}

# Loads that can read a lakefile that the process never read: `--update`; a package of the manifest with no directory,
# which the load clones; `-f` naming a TOML root that requires leanDep under another search path; and
# `.lake/package-overrides.json` loading leanDep from a lakefile that is no `module`.
case_fetchedLakefile() {
  enter fetchedLakefile
  make_git_dep resident
  printf 'name = "residentKey"\n[[require]]\nname = "leanDep"\npath = "leanDep"\n[[lean_lib]]\nname = "P"\n' \
    > depRoot.toml
  cp -r leanDep leanDepPlain
  plain_dep leanDepPlain plain
  mkdir path-1 path-2
  first LAKE_RESIDENT_ENV_IGNORE=LEAN_PATH "LEAN_PATH=$PWD/path-1" -- observe
  import_fields 1 null
  commit_origin two
  path_build path-1 --update observe
  handed_over
  same_output
  test_exp "$(git -C "$FRESH/.lake/packages/gitDep" rev-parse HEAD)" = "$(git -C origin rev-parse HEAD)"
  test_exp "$(git -C .lake/packages/gitDep rev-parse HEAD)" = "$(git -C origin rev-parse HEAD)"
  rm -rf .lake/packages/gitDep
  path_build path-1 observe
  handed_over
  same_output
  test_exp -d .lake/packages/gitDep
  path_build path-2 -f depRoot.toml P
  handed_over
  same_output
  # Under path-2, whose environment of `import Lake` the process holds: only the overridden lakefile is new
  override_lean_dep | sed 's|leanDepAlt|leanDepPlain|' > .lake/package-overrides.json
  path_build path-2 observe
  handed_over
  same_output
}

# leanDep's lakefile gets another import after a build that kept the workspace, its configuration `.olean` left in
# place: the check takes the key from the header, not from the imports of that stale `.olean`, finds it not cached and
# hands the build over. The dependency's imports array is then no longer the root's, so the fresh process imports both
# and ends after the build, as in `newArray`.
case_headerChanged() {
  local olean
  enter headerChanged
  dep_info
  first -- depInfo
  test_exp "$(cat depInfo)" = 'one one'
  import_fields 1 null
  build -- depInfo
  want_exit 0
  same_builder
  # The configuration `.olean` of the one Lean dependency (the root's is `.lake/config/0`; tomlDep's is TOML)
  olean=(.lake/config/[1-9]*/lakefile.olean)
  test_exp "${#olean[@]}" = 1
  test_exp -f "${olean[0]}"
  printf 'module\nimport Lake\nimport Lean.Data.Json\nopen Lake DSL\n\npublic section\n\npackage leanDep where\n  description := "%s"\n' \
    two > leanDep/lakefile.lean.new
  mv leanDep/lakefile.lean.new leanDep/lakefile.lean
  test_exp -f "${olean[0]}"
  against_fresh -- depInfo
  both_exit 0
  handed_over 2
  same_output
  same_value depInfo 'two one'
  if resident_on; then poll 5 not_running "$OLD_BUILDER" || fail "resident $OLD_BUILDER survived two imports by 5 s"; fi
}

# A `module` root beside leanDep's lakefile, which is no `module`: two imports arrays. Each build starts a fresh
# process, whose first load imports both as a fresh Lake does and which ends after the build. The build's peak sits
# beside a fresh Lake's for the same tree: `peakKiB` is the resident process's own `VmHWM` at its `exit` frame, and
# `peak_kib` gives `ru_maxrss` of `wait4` for the fresh `lake`, which also counts the children that it waited for.
case_twoArrays() {
  local peak
  enter twoArrays
  dep_info
  plain_dep leanDep plain
  peak=$(mktemp "$RBUILDS/peak.XXXXXX")
  for _ in 1 2 3; do
    FRESH=$WORK/$CASE-fresh
    rm -rf "$FRESH"
    cp -a . "$FRESH"
    build -- depInfo
    want_exit 0
    expect_resident "$RB_PID"
    test_exp "$(cat depInfo)" = 'plain one'
    (cd "$FRESH" && LAKE_RESIDENT=0 peak_kib "$peak" "$LAKE" build depInfo > fresh.out 2>&1) ||
      { cat "$FRESH/fresh.out"; fail "the fresh build of twoArrays failed"; }
    test_exp "$(cat "$FRESH/depInfo")" = 'plain one'
    if resident_on; then
      test_exp "$(rfield "$RB_PID" newProcess)" = true
      import_fields 2 null
      poll 5 not_running "$(builder_of "$RB_PID")" || fail "resident $(builder_of "$RB_PID") survived two imports"
      echo "twoArrays peak: peakKiB $(rfield "$RB_PID" peakKiB) (VmHWM of the resident process), fresh Lake" \
        "ru_maxrss $(cat "$peak") KiB (the fresh lake and the children it waited for)"
      test_exp "$(rfield "$RB_PID" peakKiB)" -le $(($(cat "$peak") + $(cat "$peak") / 4))
    fi
  done
}

# one_decision PID REASON: the idle log DECISIONS holds one exit decision of process PID, whose reason is REASON
one_decision() {
  local got
  got=$(jq -c --argjson p "$1" 'select(.pid == $p)' "$DECISIONS")
  [ "$(wc -l <<<"$got")" = 1 ] && [ "$(jq -r .reason <<<"$got")" = "$2" ] ||
    fail "$CASE: process $1 must log one exit decision, $2; its decisions: $(tr '\n' ' ' <<<"$got")"
}
# check_running: the status of the case's process reads `checking`: its background check runs
check_running() { [ "$(watch_value)" = checking ]; }
# gone_ms PID START SECS: waits at most SECS seconds until process PID, of start time START, has ended, and prints the
# time of the first read that found it gone, in milliseconds by the monotonic clock (the clock of the idle log's
# times); fails where it still runs
gone_ms() {
  "${PYTHON:-python3}" - "$@" <<'EOF'
import sys, time
pid, start, secs = sys.argv[1], sys.argv[2], float(sys.argv[3])
deadline = time.monotonic() + secs
def alive():
    try:
        s = open(f"/proc/{pid}/stat").read()
    except OSError:
        return False
    f = s[s.rindex(")") + 2:].split()
    return f[0] != "Z" and f[19] == start
while alive():
    if time.monotonic() > deadline:
        sys.exit(1)
    time.sleep(0.01)
print(int(time.monotonic() * 1000))
EOF
}
# ended_by_deadline PID START: process PID, of start time START, whose first decision in DECISIONS gives the idle
# deadline's origin and period, ends after that deadline and within 1,000 ms of it
ended_by_deadline() {
  local gone origin period
  origin=$(jq -s --argjson p "$1" 'map(select(.pid == $p)) | .[0].originMs' "$DECISIONS")
  period=$(jq -s --argjson p "$1" 'map(select(.pid == $p)) | .[0].periodMs' "$DECISIONS")
  gone=$(gone_ms "$1" "$2" $(((period + 5000) / 1000))) ||
    fail "$CASE: process $1, whose exit's path did not end it, still ran 5 s past its idle deadline"
  [ "$gone" -ge $((origin + period)) ] && [ "$gone" -le $((origin + period + 1000)) ] ||
    fail "$CASE: process $1 ended at $gone ms, not within 1000 ms after its idle deadline, origin $origin ms +" \
      "$period ms"
}

# An exit that a second build asks for (`--update`, which the process hands to a fresh one: `configImport`) waits once
# it is logged (LAKE_RESIDENT_HOLD_EXIT, from that build's environment), past the idle deadline of 5 s from the first
# build's end: the deadline still ends the process, which the exit's path has not ended, by origin + 6,000 ms, and logs
# no decision of its own, so the idle log holds the ask's alone. The second client builds in a new process.
case_exitDecidedOnce() {
  resident_on || return 0
  local envs pid start
  enter exitDecidedOnce
  DECISIONS=$PWD/decisions.jsonl
  GATES+=("$PWD/exit.go")
  envs=(LAKE_RESIDENT_IDLE=5 "LAKE_RESIDENT_IDLE_LOG=$DECISIONS")
  first "${envs[@]}" -- observe
  pid=$OLD_BUILDER
  start=$(proc_start_time "$pid") || fail "$CASE: process $pid ended after its first build"
  start_build "${envs[@]}" "LAKE_RESIDENT_HOLD_EXIT=$PWD/exit.go" -- --update observe
  poll 10 decided "$DECISIONS" "$pid" || fail "$CASE: process $pid logged no exit decision within 10 s"
  ended_by_deadline "$pid" "$start"
  collect "$RB_PID"
  want_exit 0
  handed_over
  test_exp ! -e exit.go
  one_decision "$pid" configImport
}

# A build whose load imports two arrays decides at its end the process's exit (`configImports`), which waits for its
# clients' answers, while a second client, welcomed during that build, waits for the turn. That client gets
# `mismatch exiting` and builds in a new process, not in the one that holds the copies of the imported files; it is no
# `configImport` handover (`handoverImports` null). The process's idle log holds its one decision, `configImports`.
case_waitingAfterImports() {
  resident_on || return 0
  local first second second_out pid
  enter waitingAfterImports
  dep_info
  plain_dep leanDep plain
  DECISIONS=$PWD/decisions.jsonl
  start_build "LAKE_RESIDENT_IDLE_LOG=$DECISIONS" -- depInfo hold
  first=$RB_PID
  test_cmd poll 60 test -f started
  pid=$(jq -r --argjson p "$first" 'select(.clientPid == $p and .phase == "start") | .builderPid' "$RLOG")
  proc_start_time "$pid" >/dev/null || fail "$CASE: process $pid of client $first ended during its build"
  start_build "LAKE_RESIDENT_IDLE_LOG=$DECISIONS" -- depInfo
  second=$RB_PID second_out=$RB_OUT
  test_cmd poll 10 grep -q 'waiting for another Lake process' "$second_out"
  touch go
  collect "$first"
  want_exit 0
  expect_resident "$first"
  test_exp "$(builder_of "$first")" = "$pid"
  import_fields 2 null
  collect "$second"
  want_exit 0
  expect_resident "$second"
  [ "$(builder_of "$second")" != "$pid" ] ||
    fail "$CASE: client $second, which waited for the turn, built in process $pid after its configImports ask"
  test_exp "$(rfield "$second" newProcess)" = true
  import_fields "" null
  poll 30 not_running "$pid" || fail "$CASE: process $pid still ran 30 s after its configImports ask"
  one_decision "$pid" configImports
}

# An exit decided between builds (SIGTERM) while the background check does not stop (held through the stop,
# LAKE_RESIDENT_WATCH_HOLD_CHECK=nostop:<file>): the exit's join of the background task waits, and the idle deadline
# still ends the process, within 1,000 ms, with the exit's decision alone in the idle log. The idle period is 10 s: the
# signal comes once the check is held, and the timer reads it within 500 ms, both before the deadline.
case_exitBackstop() {
  resident_on || return 0
  local pid start
  enter exitBackstop
  DECISIONS=$PWD/decisions.jsonl
  GATES+=("$PWD/check.go")
  build LAKE_RESIDENT_IDLE=10 "LAKE_RESIDENT_IDLE_LOG=$DECISIONS" \
    "LAKE_RESIDENT_WATCH_HOLD_CHECK=nostop:$PWD/check.go" -- P
  want_exit 0
  expect_resident "$RB_PID"
  pid=$(builder_of "$RB_PID")
  start=$(proc_start_time "$pid") || fail "$CASE: process $pid ended after its build"
  poll 8 check_running || fail "$CASE: process $pid ran no background check within 8 s of its build"
  kill -TERM "$pid"
  poll 5 decided "$DECISIONS" "$pid" || fail "$CASE: process $pid logged no exit decision within 5 s of SIGTERM"
  ended_by_deadline "$pid" "$start"
  test_exp ! -e check.go
  one_decision "$pid" sigterm
}

# An idle exit decided while a build frees what it held (its keep held, LAKE_RESIDENT_WATCH_HOLD_KEEP), after SIGTERM
# came during that build, waits once it is logged (LAKE_RESIDENT_HOLD_EXIT). The build's client, stopped before the
# build's end so that its connection stays open until then, then goes, which runs the orphaned build's exit
# (`exitIfOrphaned`) after the idle one. The process ends, at once or once the idle exit's hold ends, with the idle
# decision alone in the idle log.
case_exitOrphanedAfterIdle() {
  resident_on || return 0
  local client pid start
  enter exitOrphanedAfterIdle
  DECISIONS=$PWD/decisions.jsonl
  GATES+=("$PWD/keep.go" "$PWD/exit.go")
  start_build LAKE_RESIDENT_IDLE=2 "LAKE_RESIDENT_IDLE_LOG=$DECISIONS" "LAKE_RESIDENT_HOLD_EXIT=$PWD/exit.go" \
    "LAKE_RESIDENT_WATCH_HOLD_KEEP=modules:$PWD/keep.go" -- hold
  client=$RB_PID
  test_cmd poll 60 test -f started
  pid=$(jq -r --argjson p "$client" 'select(.clientPid == $p and .phase == "start") | .builderPid' "$RLOG")
  start=$(proc_start_time "$pid") || fail "$CASE: process $pid of client $client ended during its build"
  kill -TERM "$pid"
  kill -STOP "$client"
  touch go
  poll 10 decided "$DECISIONS" "$pid" || fail "$CASE: process $pid logged no exit decision within 10 s of its build"
  sleep 0.5
  proc_alive "$pid" "$start" ||
    fail "$CASE: process $pid ended before its build's client went; its decisions: $(tr '\n' ' ' < "$DECISIONS")"
  kill -KILL "$client"
  collect "$client"
  want_exit 137
  poll 2 not_running "$pid" || touch exit.go
  poll 5 not_running "$pid" || fail "$CASE: process $pid still ran 5 s after its client went and its exit's hold ended"
  test_exp ! -e keep.go
  one_decision "$pid" idle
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

# sub_dir_dep: requires gitDep from origin/ in its directory sub (`/ "sub"`) at origin's first commit ($rev), whose
# sub/data.txt is `one`; origin's second commit ($rev2) makes it `two`. The target depData copies it from the loaded
# gitDep.
sub_dir_dep() {
  mkdir -p origin/sub
  printf 'name = "gitDep"\n' > origin/sub/lakefile.toml
  printf 'one\n' > origin/sub/data.txt
  git -C origin init -q
  git -C origin -c user.name=test -c user.email=test@example.com add .
  git -C origin -c user.name=test -c user.email=test@example.com commit -qm one
  rev=$(git -C origin rev-parse HEAD)
  printf 'two\n' > origin/sub/data.txt
  git -C origin -c user.name=test -c user.email=test@example.com commit -qam two
  rev2=$(git -C origin rev-parse HEAD)
  printf '\nrequire gitDep from git "%s" @ "%s" / "sub"\n' "$PWD/origin" "$rev" >> lakefile.lean
  cat >> lakefile.lean <<'EOF'

target depData pkg : Unit := Job.async do
  let some dep ← findPackageByName? `gitDep | error "residentKey: no gitDep"
  IO.FS.writeFile (pkg.dir / "depData") (← IO.FS.readFile (dep.dir / "data.txt"))
EOF
}
# sub_dir_check DIR: the checks read the state of gitDep's repository at its root, DIR/gitDep, as `materializeGitRepo`
# does. After a checkout of $rev2 there, a fresh Lake checks the manifest's revision out again.
sub_dir_check() {
  local dep=$PWD/$1/gitDep
  first -- depData
  test_exp "$(cat depData)" = one
  git -C "$dep" fetch -q origin
  git -C "$dep" checkout -q --detach "$rev2"
  test_exp "$(cat "$dep/sub/data.txt")" = two
  against_fresh -- depData
  both_exit 0
  same_builder
  test_exp "$(cat "$FRESH/depData")" = one
  [ "$(cat depData)" = one ] || fail "$CASE: after a checkout of another revision in the repository $1/gitDep of a" \
    "dependency in its directory sub, the build read '$(cat depData)', a fresh Lake 'one' at the manifest's revision"
  test_exp "$(git -C "$FRESH/$1/gitDep" rev-parse HEAD)" = "$rev"
  test_exp "$(git -C "$dep" rev-parse HEAD)" = "$rev"
}
case_loadInputs-git-subDir() {
  local rev rev2
  enter loadInputs-git-subDir
  sub_dir_dep
  sub_dir_check .lake/packages
}
# The manifest's packagesDir, deps, differs from the lakefile's, .lake/packages, as after a change of the lakefile's
# that no `lake update` followed: the load finds gitDep under the manifest's, and so must the checks of its repository.
case_loadInputs-git-subDir-packagesDir() {
  local rev rev2
  enter loadInputs-git-subDir-packagesDir
  sub_dir_dep
  timeout 60 "$LAKE" resolve-deps > resolve.out 2>&1 || { cat resolve.out; fail "resolve-deps failed"; }
  mv .lake/packages deps
  jq '.packagesDir = "deps"' lake-manifest.json > lake-manifest.json.new
  mv lake-manifest.json.new lake-manifest.json
  sub_dir_check deps
}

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

# idle + root file identity changes: timer exits within its 1 s polling interval.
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
  if resident_on; then wait_idle "$OLD_BUILDER"; fi
  replace_identity "$file"
  if resident_on; then wait_input_exit "$OLD_BUILDER"; fi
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
  if resident_on; then wait_idle "$OLD_BUILDER"; fi
  replace_identity lakefile.toml
  if resident_on; then wait_input_exit "$OLD_BUILDER"; fi
  build -- P
  want_exit 0
  new_builder
}

# building + another environment: request an exit, finish the first build, then replace the process. The retire's note
# names what differs by the salted digests of the key's parts (`keyParts`): the environment's RESIDENT_KEY_VALUE alone,
# with no value.
case_envChangeWhileBusy() {
  resident_on || return 0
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
  test_cmd poll 30 retiring_here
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
  retired_by "$second_client" "$OLD_BUILDER" '.why == "other-key" and .signal == "15"
    and .processKeyHash != .clientKeyHash and .keyParts.parts == ["env"]
    and .keyParts.envDiffer == ["RESIDENT_KEY_VALUE"] and .keyParts.envAdded == [] and .keyParts.envMissing == []
    and (tostring | (contains("\"one\"") or contains("\"two\"")) | not)'
}

# retiring_here: the pod registry's entry of this case's workspace reads `retiring`: a client has retired its process
retiring_here() {
  jq -se --arg w "$(pwd -P)" 'any(.[]; .workspace == $w and .phase == "retiring")' \
    "$LAKE_RESIDENT_POD_DIR"/pod/*.json >/dev/null 2>&1
}

# retired_by CLIENT PID TEST: a log line of client CLIENT notes its retire of process PID, and that note satisfies the
# jq condition TEST
retired_by() {
  jq -se --argjson c "$1" --argjson p "$2" \
    "any(.[]; .clientPid == \$c and any(.retired[]?; .server.pid == \$p and ($3)))" "$RLOG" >/dev/null ||
    fail "$CASE: no line of client $1 notes its retire of process $2 with $3:" \
      "$(jq -c --argjson c "$1" 'select(.clientPid == $c)' "$RLOG")"
}

# building + a Lake build changed in place (the executable's identity): the next client retires the process with
# SIGTERM and notes why, with the changed file's identity in the process's record and as the client read it; the first
# build ends in that process, and the next client builds in a new one.
case_lakeBuildChangeWhileBusy() {
  resident_on || return 0
  enter lakeBuildChangeWhileBusy
  LAKE=$WORK/lake-a/bin/lake
  start_build -- hold
  first_client=$RB_PID
  test_cmd poll 60 test -f started
  OLD_BUILDER=$(jq -r --argjson p "$first_client" 'select(.clientPid == $p and .phase == "start") | .builderPid' \
    "$RLOG")
  test_exp -n "$OLD_BUILDER"
  touch "$WORK/lake-a/bin/lake"
  start_build -- observe
  second_client=$RB_PID
  test_cmd poll 30 retiring_here
  touch go
  collect "$first_client"
  want_exit 0
  test_exp "$(builder_of "$first_client")" = "$OLD_BUILDER"
  collect "$second_client"
  LAKE=$ORIGINAL_LAKE
  want_exit 0
  RB_PID=$second_client
  new_builder
  retired_by "$second_client" "$OLD_BUILDER" '.why == "lake-build-changed" and .signal == "15"
    and any(.changed[]; (.path | endswith("/lake-a/bin/lake")) and .process != .client and .client != null)'
}

# start_line PID: the client log holds the start line of client PID, which it writes once a process welcomed it
start_line() { [ -n "$(jq -c --argjson p "$1" 'select(.clientPid == $p and .phase == "start")' "$RLOG" 2>/dev/null)" ]; }

# A process stopped after it welcomed a build client, before that build sets its phase (each build waits 10 s once it
# holds the turn): its record says `building` from the welcome, so the next client, whose `hello` gets no answer,
# retires it with no SIGKILL. Once the process goes on, the first build ends in it, and the next client builds in a new
# process.
case_stoppedBeforeBuild() {
  resident_on || return 0
  local delay=LAKE_RESIDENT_TURN_DELAY_MS=10000 pid start entry client next
  enter stoppedBeforeBuild
  first "$delay" -- observe
  pid=$OLD_BUILDER
  start=$(proc_start_time "$pid")
  entry=$LAKE_RESIDENT_POD_DIR/pod/$(resident_id_of "$pid").json
  wait_idle "$pid"
  start_build "$delay" -- observe
  client=$RB_PID
  poll 60 start_line "$client" || fail "stoppedBeforeBuild: process $pid did not welcome client $client within 60 s"
  kill -STOP "$pid"
  start_build "$delay" -- observe
  next=$RB_PID
  poll 20 not_admitted "$entry" || fail "stoppedBeforeBuild: client $next did not retire the stopped process $pid"
  for _ in $(seq 20); do
    proc_alive "$pid" "$start" || fail "stoppedBeforeBuild: client $next ended the stopped process $pid, whose" \
      "welcomed client $client waited for its build"
    sleep 0.1
  done
  resident_signal CONT "$pid" "$start"
  collect "$client"
  want_exit 0
  expect_resident "$client"
  test_exp "$(builder_of "$client")" = "$pid"
  collect "$next"
  want_exit 0
  expect_resident "$next"
  expect_new "$next" true
  test_exp "$(builder_of "$next")" != "$pid"
}

# Changed record protocol format: no resident build is sent.
case_formatMismatch() {
  resident_on || return 0
  enter formatMismatch
  first -- observe
  # The process writes its record again once it reads idle, and once it writes its Lake build's SHA-256s after its
  # first build (`lake resident status --hash` then reads `done`): either write would undo the edit
  wait_idle "$OLD_BUILDER"
  wait_hash 60 done
  record=$(resident_record "$OLD_BUILDER")
  jq '.format = 2' "$record" > "$record.new"
  mv "$record.new" "$record"
  build -- observe
  want_exit 0
  expect_local "$RB_PID" unreachable
}

# Build options take effect per invocation, not the first build's options.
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

# The test's own LAKE_RESIDENT=0 command must really fall back, even with a live process.
case_offSetting() {
  enter offSetting
  first -- observe
  build LAKE_RESIDENT=0 -- observe
  want_exit 0
  expect_local "$RB_PID" off
  if resident_on; then test_cmd kill -0 "$OLD_BUILDER"; fi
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
  loadInputs-packageOverrides loadInputs-overridesDuringLoad loadInputs-overridesNoManifest loadInputs-lakeConfig \
  loadInputs-packagesFile loadInputs-packagesFileDuringParse loadInputs-packagesOption loadInputs-depConfigChoice \
  loadInputs-clonedDepConfigChoice loadInputs-copiedDepConfigChoice loadInputs-movingRev loadInputs-importedModule \
  loadInputs-rootLakefileDuringBuild loadInputs-rootLakefileDuringLoad loadInputs-configFileOption loadInputs-R \
  loadInputs-update loadInputs-lakeEnv secondImport \
  newArray fetchedLakefile headerChanged twoArrays exitDecidedOnce waitingAfterImports exitBackstop \
  exitOrphanedAfterIdle \
  loadInputs-git-head loadInputs-git-localChanges loadInputs-git-remoteUrl loadInputs-git-subDir \
  loadInputs-git-subDir-packagesDir \
  lakeEnvBuildOnly lakefileChange manifestChange toolchainChange lakefileChange-toml envChangeWhileBusy \
  lakeBuildChangeWhileBusy \
  stoppedBeforeBuild formatMismatch optionChange reconfigure offSetting

if [ -n "$ONLY_CASE" ] && [ "$RAN_CASES" = 0 ]; then fail "RESIDENT_KEY_CASES names no case of this test: $ONLY_CASE"; fi

resident_end
