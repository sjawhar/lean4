#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh

# Check the built-in reader inventory in both directions before running the readers.
new_chain inventory
cp inventory.lean "$W/inventory/"
lake_at facets "$W/inventory" env lean --run inventory.lean
cut -d ' ' -f 1,2 facets.txt | grep -v '^#' | sort > "$W/expected-facets"
sort "$W/facets.stdout" > "$W/actual-facets"
test_cmd diff -u "$W/expected-facets" "$W/actual-facets"

help_commands() {
  "$PYTHON" -c 'import re, sys
prefix = sys.argv[1]
listing = False
for line in sys.stdin:
    if re.fullmatch(r"(?:STAGING )?COMMANDS:\s*", line): listing = True
    elif line.strip() and not line.startswith(" "): listing = False
    elif listing and line.strip(): print(prefix + line.split()[0])' "$1"
}
{
  "$LAKE" help | help_commands ''
  "$LAKE" cache help | help_commands cache:
  "$LAKE" help script | help_commands script:
  for name in query-kind upgrade resolve-deps setup-file exec reservoir-config version-tags self-check help cache:help script:help; do
    if [ "$name" != help ]; then
      args=()
      IFS=: read -r -a args <<< "$name"
      lake_at "dispatch-$name" "$W/inventory" "${args[@]}" >&2 || true
      no_match_text "unknown command" "$W/dispatch-$name.stderr" >&2
    fi
    printf '%s\n' "$name"
  done
} | sort -u > "$W/actual-commands"
# `help` is also invoked above to obtain the top-level listing.
grep -v '^#' commands.txt | cut -d ' ' -f 1 | sort > "$W/expected-commands"
test_cmd diff -u "$W/expected-commands" "$W/actual-commands"

seed_chain
fresh_chain held
export LAKE_REMOTE_EXEC_LAZY=1
clone_held() {
  cp -r "$W/${2:-held}" "$W/$1"
  export LAKE_CACHE_DIR="$W/$1-cache"
}
assert_imports() {
  test_cmd_eq '' requests "$1" run
  test_cmd_eq $'lib/lean/T/A.olean\nlib/lean/T/B.olean' materialized "$1"
  files_match "$W/seed" "$W/$1" "${imports[@]}"
  held_only "$W/$1" T.A olean
  held_only "$W/$1" T.B olean
  held_only "$W/$1" T.C
}

# E-1: an unlisted by-path read can work even before any build in this invocation.
clone_held env-read
LAKE_REMOTE_EXEC_LAZY=0 service_at env-eager "$W/seed" env lean T/C.lean
service_at env-read "$W/env-read" env lean T/C.lean
match_command env-eager "$W/seed" env-read "$W/env-read"
assert_imports env-read

# Invocations of env with no existing Lean source argument do not need the service.
clone_held env-no-file
service_at env-no-file "$W/env-no-file" env printf '%s\n' missing.lean
test_cmd_eq '' requests env-no-file
held_only "$W/env-no-file" T.A

# E-2/E-3: use the editor's header input, both with and without --no-build --no-cache.
for mode in setup setup-no-build; do
  args=()
  if [ "$mode" = setup-no-build ]; then args=(--no-build --no-cache); fi
  clone_held "$mode"
  LAKE_REMOTE_EXEC_LAZY=0 service_at "$mode-eager" "$W/seed" setup-file T/C.lean - "${args[@]}" <<< "$C_HEADER"
  service_at "$mode" "$W/$mode" setup-file T/C.lean - "${args[@]}" <<< "$C_HEADER"
  match_command "$mode-eager" "$W/seed" "$mode" "$W/$mode"
  assert_imports "$mode"
  lazy_check setup-paths "$W/$mode.stdout" "$W/$mode"
done

clone_held lean-read
LAKE_REMOTE_EXEC_LAZY=0 service_at lean-eager "$W/seed" lean T/C.lean
service_at lean-read "$W/lean-read" lean T/C.lean
match_command lean-eager "$W/seed" lean-read "$W/lean-read"
assert_imports lean-read

clone_held lint
LAKE_REMOTE_EXEC_LAZY=0 service_at lint-eager "$W/seed" lint --builtin-only T.C
service_at lint "$W/lint" lint --builtin-only T.C
match_command lint-eager "$W/seed" lint "$W/lint"
test_cmd_eq '' requests lint run
test_cmd_eq $'lib/lean/T/A.olean\nlib/lean/T/B.olean\nlib/lean/T/C.olean' materialized lint
files_match "$W/seed" "$W/lint" "${imports[@]}" T.C:olean
for mod in "${chain[@]}"; do held_only "$W/lint" "$mod" olean; done

# Shake accepts only module-system sources. It loads the root and its imports.
for mode in 0 1; do
  tree="$W/shake-$mode"
  make_records "$tree"
  printf '\n[[lean_lib]]\nname = "ShakeRoot"\n' >> "$tree/lakefile.toml"
  printf 'module\nimport M\n/-! A module for Shake to inspect. -/\npublic def root : Nat := m\n' > "$tree/ShakeRoot.lean"
  export LAKE_CACHE_DIR="$W/shake-$mode-cache"
  LAKE_REMOTE_EXEC_LAZY=$mode remote_build "shake-seed-$mode" "$tree" ShakeRoot:elabArts
  LAKE_REMOTE_EXEC_LAZY=$mode service_at "shake-$mode" "$tree" shake --force ShakeRoot
done
match_command shake-0 "$W/shake-0" shake-1 "$W/shake-1"
test_cmd_eq '' requests shake-1 run
shake_parts=("${module_imports[@]}" ShakeRoot:olean ShakeRoot:olean.server ShakeRoot:olean.private ShakeRoot:ir.sig ShakeRoot:ir)
files_match "$W/shake-0" "$W/shake-1" "${shake_parts[@]}"
for mod in M ShakeRoot; do held_only "$W/shake-1" "$mod" olean olean.server olean.private ir.sig ir; done

make_records "$W/facet-seed"
make_records "$W/facet-held"
LAKE_REMOTE_EXEC_LAZY=0 remote_build facet-seed "$W/facet-seed" M:elabArts P:elabArts
remote_build facet-held "$W/facet-held" M:elabArts P:elabArts

# A compiled module outside the workspace imports a held workspace root. A second
# copy of that root on LEAN_PATH must not take precedence over the held copy.
external="$W/external-lean"
mkdir "$external"
cat > "$external/ReaderExternal.lean" <<'LEAN'
module
public import M
/-! A module compiled outside Lake that uses a workspace import. -/
public def externalValue : Nat := m
LEAN
printf 'module\npublic def m : Nat := 17\n' > "$external/M.lean"
(
  cd "$external"
  LEAN_PATH="$W/facet-seed/.lake/build/lib/lean" test_cmd lean -o ReaderExternal.olean ReaderExternal.lean
  test_cmd lean -o M.olean M.lean
)
for command in env shake; do
  label="$command-external"
  clone_held "$label" facet-held
  tree="$W/$label"
  if [ "$command" = env ]; then
    printf 'module\nimport ReaderExternal\n#check externalValue\n' > "$tree/Read.lean"
    LEAN_PATH="$external" service_at "$label" "$tree" env bash -c 'exec lean "$1"' bash Read.lean
    match_text 'externalValue : Nat' "$W/$label.stdout"
  else
    LEAN_PATH="$external" LEAN_SRC_PATH="$external" \
      service_at "$label" "$tree" shake --force --keep-public ReaderExternal
  fi
  test_cmd_eq '' requests "$label" run
  test_cmd_eq $'lib/lean/M.ir\nlib/lean/M.ir.sig\nlib/lean/M.olean\nlib/lean/M.olean.private\nlib/lean/M.olean.server' \
    materialized "$label"
  files_match "$W/facet-seed" "$tree" "${module_imports[@]}"
  held_only "$W/$label" M olean olean.server olean.private ir.sig ir
  held_only "$W/$label" P
done
test_cmd rm -f "$W/shake-external/.lake/build.lock"
LAKE_KEPT_CHECKER=true LEAN_PATH="$external" LEAN_SRC_PATH="$external" \
  service_at shake-no-fetch "$W/shake-external" shake --force --keep-public ReaderExternal
test_cmd_eq '' requests shake-no-fetch
test_exp ! -e "$W/shake-external/.lake/build.lock"

# Public file facets of build and query must write only the file the caller requested.
while read -r kind facet reader; do
  [ "$kind" = module ] || continue
  ext=${facet#module.}
  case $reader in
    file) ;;
    bitcode) [ -f "$W/facet-seed/.lake/build/ir/M.bc" ] || continue ;;
    *) continue ;;
  esac
  dir=lib/lean
  if [[ $ext = c || $ext = bc ]]; then dir=ir; fi
  for command in build query; do
    label="$command-$ext"
    clone_held "$label" facet-held
    LAKE_REMOTE_EXEC_LAZY=0 service_at "$label-eager" "$W/facet-seed" "$command" "+M:$ext"
    service_at "$label" "$W/$label" "$command" "+M:$ext"
    if [ "$command" = query ]; then match_command "$label-eager" "$W/facet-seed" "$label" "$W/$label"; fi
    test_cmd_eq '' requests "$label" run
    test_cmd_eq "$dir/M.$ext" materialized "$label"
    held_only "$W/$label" M "$ext"
    held_only "$W/$label" P
    files_match "$W/facet-seed" "$W/$label" "M:$ext"
  done
done < facets.txt

# An editor outside the package can import a module-system module's full set of artifacts.
for mode in 0 1; do
  if [ "$mode" = 0 ]; then tree="$W/facet-seed"; else clone_held setup-module facet-held; tree="$W/setup-module"; fi
  cat > "$tree/Read.lean" <<'LEAN'
module
import all M
/-! An external editor file whose import is held by the service. -/
example : m = 2 := rfl
LEAN
  LAKE_REMOTE_EXEC_LAZY=$mode service_at "setup-module-$mode" "$tree" setup-file Read.lean --no-build --no-cache
done
match_command setup-module-0 "$W/facet-seed" setup-module-1 "$W/setup-module"
test_cmd_eq $'lib/lean/M.ir\nlib/lean/M.ir.sig\nlib/lean/M.olean\nlib/lean/M.olean.private\nlib/lean/M.olean.server' \
  materialized setup-module-1
test_cmd_eq '' requests setup-module-1 run
files_match "$W/facet-seed" "$W/setup-module" "${module_imports[@]}"
held_only "$W/setup-module" M olean olean.server olean.private ir.sig ir
held_only "$W/setup-module" P

# With the usage cutoff on, a source sent by path leaves a result with no trace to name its
# record, so lazy mode writes all of its outputs: a later command can import it.
(
  label=untraced-by-path
  tree="$W/$label"
  export LAKE_USAGE_CUTOFF=1 FAKE_INLINE_SOURCE_PATH=0 LAKE_CACHE_DIR="$tree-cache"
  make_records "$tree"
  printf '\n[[lean_lib]]\nname = "N"\n' >> "$tree/lakefile.toml"
  printf 'module\npublic import M\n/-! A module-system importer of `M`. -/\npublic def n : Nat := m + 1\n' > "$tree/N.lean"
  remote_build "$label" "$tree" M:elabArts N:elabArts
  for mod in M N; do test_exp ! -e "$tree/.lake/build/lib/lean/$mod.trace"; done
  cat > "$tree/Read.lean" <<'LEAN'
module
import all M
import all N
/-! An editor file whose imports have service results with no trace. -/
example : m = 2 := rfl
example : n = 3 := rfl
LEAN
  service_at "$label-env" "$tree" env lean Read.lean
  test_cmd_eq '' requests "$label-env" run materialize
  "$PYTHON" - "$W/$label.jsonl" "$tree" M N <<'PY'
import hashlib, json, sys
from pathlib import Path

log, tree, *modules = sys.argv[1:]
lines = {row['target']: row for row in map(json.loads, Path(log).read_text().splitlines()) if row['kind'] == 'lean'}
for mod in modules:
    outputs = lines[mod]['outputs'] or {}
    assert {'olean.server', 'olean.private'} <= outputs.keys(), (mod, lines[mod])
    for ext, want in outputs.items():
        # Lake packs the cutoff records into the `.usepack`.
        if ext in ('usage', 'resolved'):
            continue
        base = Path(tree) / '.lake/build' / ('ir' if ext in ('c', 'bc') else 'lib/lean')
        data = (base / f"{mod.replace('.', '/')}.{ext}").read_bytes()
        assert f'{hashlib.sha256(data).hexdigest()}/{len(data)}' == want, (mod, ext)
PY
)

# The postponed IR compiler is local. It reads P's own olean and creates the IR and C outputs.
clone_held postponed facet-held
LAKE_REMOTE_EXEC_LAZY=0 service_at postponed-eager "$W/facet-seed" build +P:irArts
service_at postponed "$W/postponed" build +P:irArts
match_text lib/lean/P.olean <(materialized postponed)
test_cmd_eq '' requests postponed run
files_match "$W/facet-seed" "$W/postponed" P:ir P:ir.sig P:c
held_only "$W/postponed" M

# Source, metadata and dependency facets can replay the build graph without fetching any module bytes.
while read -r kind facet reader; do
  if [[ $kind != module || ( $reader != metadata && $reader != dependencies ) ]]; then continue; fi
  target="+T.C:${facet#module.}"
  label="query-${facet#module.}"
  clone_held "$label"
  service_at "$label" "$W/$label" query "$target"
  test_cmd_eq '' requests "$label" run materialize
  for mod in "${chain[@]}"; do held_only "$W/$label" "$mod"; done
done < facets.txt

# The archive facet and lake pack read the outputs they put in an archive.
for command in build query; do
  label="$command-ltar"
  clone_held "$label" facet-held
  service_at "$label" "$W/$label" "$command" +M:ltar
  lazy_check all-fetched "$W/$label.requests" "$W/$label" M
  test_exp -f "$W/$label/.lake/build/ir/M.ltar"
  held_only "$W/$label" P
done
clone_held pack
# Creating a real directory symlink from the shell is portable on Unix.
if [ "$OS" != Windows_NT ]; then
  test_cmd ln -s . "$W/pack/.lake/build/lib/lean/loop"
fi
LAKE_KEPT_CHECKER=true LAKE_REMOTE_EXEC_LAZY=0 service_at pack-eager "$W/seed" pack "$W/eager.tar.gz"
test_cmd_eq '' requests pack-eager
service_at pack "$W/pack" pack "$W/lazy.tar.gz"
lazy_check all-fetched "$W/pack.requests" "$W/pack" "${chain[@]}"
lazy_check same-outputs "$W/seed" "$W/pack" "${chain[@]}"
mkdir "$W/eager-archive" "$W/lazy-archive"
tar -xf "$W/eager.tar.gz" -C "$W/eager-archive"
tar -xf "$W/lazy.tar.gz" -C "$W/lazy-archive"
if [ "$OS" != Windows_NT ]; then
  test_exp -L "$W/lazy-archive/lib/lean/loop"
  test_cmd rm "$W/lazy-archive/lib/lean/loop"
fi
# Traces list the source path of the tree that built them; all other bytes must match.
for entry in eager:seed lazy:held; do
  for mod in "${chain[@]}"; do
    trace="$W/${entry%:*}-archive/lib/lean/${mod//.//}.trace"
    lazy_check text "$trace" "$W/${entry#*:}" "$LAKE_REMOTE_EXEC_SYSROOT" > "$trace.normalized"
    test_cmd mv "$trace.normalized" "$trace"
  done
done
test_cmd diff -r "$W/eager-archive/lib" "$W/lazy-archive/lib"
clone_held upload
mkdir "$W/bin"
printf '%s\n' '#!/usr/bin/env bash' 'test "$1 $2 $3" = "release upload fixture-tag" && test -s "$4"' > "$W/bin/gh"
chmod +x "$W/bin/gh"
PATH="$W/bin:$PATH" service_at upload "$W/upload" upload fixture-tag
lazy_check all-fetched "$W/upload.requests" "$W/upload" "${chain[@]}"

# The cache commands read an existing mapping, not that module's held service files.
# Copy a map with real archives into a tree whose cache does not contain the archives.
clone_held map-source
LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true \
  service_at map-source "$W/map-source" build T.C -o .lake/outputs.jsonl
clone_held map-missing
cp "$W/map-source/.lake/outputs.jsonl" "$W/map-missing/.lake/outputs.jsonl"
status_is 1 service_at stage-missing "$W/map-missing" cache stage .lake/outputs.jsonl staged
match_text 'artifact not found in cache' "$W/stage-missing.stderr"
(cd "$W/map-missing" && printf '.lake/\n' > .gitignore && init_git)
LAKE_CACHE_KEY=test:test LAKE_CACHE_ARTIFACT_ENDPOINT=http://127.0.0.1:1/artifacts \
  LAKE_CACHE_REVISION_ENDPOINT=http://127.0.0.1:1/revisions \
  status_is 1 service_at put-missing "$W/map-missing" cache put .lake/outputs.jsonl --scope=fixture
match_text 'artifact not found in cache' "$W/put-missing.stderr"
for label in stage-missing put-missing; do test_cmd_eq '' requests "$label" run materialize; done
for mod in "${chain[@]}"; do held_only "$W/map-missing" "$mod"; done

# Native C compilation takes the input by digest on the service. On local fallback it
# fetches just the C input. Alias facets use the same paths as the explicit object facets.
export LAKE_REMOTE_EXEC_CC="$(command -v cc)"
if command -v ld.lld >/dev/null; then
  export LAKE_REMOTE_EXEC_PATH="$(dirname "$(command -v ld.lld)"):/usr/bin:/bin"
fi
for ext in c.o c.o.export c.o.noexport o o.export o.noexport dynlib linkInfoExport linkInfoNoExport; do
  label="native-$ext"
  clone_held "$label"
  service_at "$label" "$W/$label" query "+T.A:$ext"
  c_target=T.A:c.o.export
  if [[ $ext = *.noexport || ( $OS = Windows_NT && ( $ext = c.o || $ext = o || $ext = linkInfoNoExport ) ) ]]; then
    c_target=T.A:c.o.noexport
  fi
  lazy_check by-digest "$W/$label.requests" "$W/$label" "$c_target" T.A c
  held_only "$W/$label" T.A
  held_only "$W/$label" T.B
  held_only "$W/$label" T.C
done
clone_held native-local
FAKE_UNAVAILABLE_TARGET=T.A:c.o.export LAKE_REMOTE_EXEC_FALLBACK=local \
  service_at native-local "$W/native-local" build +T.A:c.o.export
test_cmd_eq 'ir/T/A.c' materialized native-local
files_match "$W/seed" "$W/native-local" T.A:c
held_only "$W/native-local" T.A c
if [ -f "$W/facet-seed/.lake/build/ir/M.bc" ]; then
  clone_held bc-native facet-held
  service_at bc-native "$W/bc-native" build +M:bc.o
  test_cmd_eq 'ir/M.bc' materialized bc-native
  files_match "$W/facet-seed" "$W/bc-native" M:bc
  held_only "$W/bc-native" M bc
fi

# A module in a precompiled library supplies both module and native inputs to its importer.
# Only native outputs need local paths here, not the precompiled module's Lean artifacts.
(
  # This fixture needs Lake's plugin to be under the Lean sysroot.
  with_toolchain precompiled-toolchain
  for mode in 0 1; do
    tree="$W/precompiled-$mode"
    mkdir "$tree"
    cp -r "$REMOTE_FIXTURES/native/." "$tree/"
    chmod -R u+w "$tree"
    LAKE_REMOTE_EXEC_LAZY=$mode LAKE_CACHE_DIR="$W/precompiled-$mode-cache" \
      remote_build "precompiled-$mode" "$tree" Use2 Nat0:shared
  done
)
for mod in Nat0 Nat0.Tac Nat0.Use Use2; do held_only "$W/precompiled-1" "$mod"; done
lazy_check by-digest "$W/precompiled-1.requests" "$W/precompiled-1" Use2 Nat0 olean

# The driver and native library facets need object files, but the resulting executable
# and archives do not consume the held Lean outputs. Run the executable both ways.
clone_held drivers
cat > "$W/drivers/lakefile.toml" <<'TOML'
name = "cutoff"
testDriver = "Driver"
defaultTargets = ["T"]
[[lean_lib]]
name = "T"
[[lean_exe]]
name = "Driver"
TOML
cat > "$W/drivers/T.lean" <<'LEAN'
import T.C
/-! The root of the library used by the facet inventory. -/
LEAN
cat > "$W/drivers/Driver.lean" <<'LEAN'
import T.C
/-! A test driver whose result uses the native build of its imports. -/
def main : IO Unit := IO.println s!"native result: {c}"
LEAN
service_at driver-prime "$W/drivers" build T Driver
for command in exe exec test; do
  args=()
  [ "$command" = test ] || args=(Driver)
  service_at "driver-$command" "$W/drivers" "$command" "${args[@]}"
  match_text 'native result: 3' "$W/driver-$command.stdout"
  test_cmd_eq '' requests "driver-$command" run materialize
done
cp "$HERE/../samply/mock-samply.py" "$W/bin/samply"
chmod +x "$W/bin/samply"
PATH="$W/bin:$PATH" service_at driver-samply "$W/drivers" samply --raw -o profile.json.gz Driver \
  -- --rate 123 -- 'an argument with spaces' --flag
test_exp -s "$W/drivers/profile.json.gz"
test_cmd_eq '' requests driver-samply run materialize
while read -r kind facet reader; do
  name=${facet#*.}
  case $kind in
    lean_lib) target=T ;;
    lean_exe) target=Driver ;;
    package) [ "$reader" != cache ] || continue; target='' ;;
    *) continue ;;
  esac
  label="aggregate-$kind-$name"
  service_at "$label" "$W/drivers" query "$target:$name"
  for mod in "${chain[@]}" T Driver; do held_only "$W/drivers" "$mod"; done
done < facets.txt

# Package archive facets use their own transport, not a module's service record.
while read -r kind facet reader; do
  [[ $kind = package && $reader = cache ]] || continue
  name=${facet#package.}
  label="aggregate-package-$name"
  clone_held "$label"
  case $name in
    opt*) status=0 ;;
    *) status=1 ;;
  esac
  RESERVOIR_API_URL=http://127.0.0.1:1 status_is "$status" \
    service_at "$label" "$W/$label" query ":$name"
  test_cmd_eq '' requests "$label" run materialize
  for mod in "${chain[@]}"; do held_only "$W/$label" "$mod"; done
done < facets.txt

# Local input and external-library facets do not use module artifacts.
clone_held externals
cp "$REMOTE_FIXTURES/ext/lakefile.lean" "$REMOTE_FIXTURES/ext/ext.c" "$W/externals/"
chmod u+w "$W/externals/lakefile.lean"
cat >> "$W/externals/lakefile.lean" <<'LEAN'

input_file anInput where
  path := "ext.c"

input_dir inputs where
  path := "T"
LEAN
while read -r kind facet _; do
  case $kind in
    extern_lib) target=libleanext ;;
    input_file) target=anInput ;;
    input_dir) target=inputs ;;
    *) continue ;;
  esac
  name=${facet#*.}
  label="$kind-$name"
  service_at "$label" "$W/externals" -f lakefile.lean query "$target:$name"
  for mod in "${chain[@]}"; do held_only "$W/externals" "$mod"; done
done < facets.txt

# These commands inspect configuration, sources, scripts, or cache metadata,
# not outputs of a module. Each starts with a copy of the held traces.
while read -r command reader; do
  [ "$reader" = none ] || continue
  label="nonreader-$command"
  clone_held "$label"
  tree="$W/$label"
  status=0
  IFS=: read -r -a args <<< "$command"
  case $command in
    new) args+=(fixture lib.toml --offline) ;;
    init) mkdir "$tree/sample"; args=(-d sample init fixture lib.toml --offline) ;;
    scripts|run|script:*)
      cp "$HERE/../driver/script.lean" "$tree/script.lean"
      chmod u+w "$tree/script.lean"
      printf '\nlean_lib T\n' >> "$tree/script.lean"
      args=(-f script.lean "${args[@]}")
      case $command in
        run|script:run) args+=(driver) ;;
        script:doc) args+=(driver); status=1 ;;
      esac ;;
    unpack) args+=("$W/eager.tar.gz") ;;
    translate-config) args+=(lean translated.lean) ;;
    query-kind) args+=(+T.A:olean) ;;
    check-test|check-lint) status=1 ;;
  esac
  status_is "$status" service_at "$label" "$tree" "${args[@]}"
  test_cmd_eq '' requests "$label" run materialize
done < commands.txt
service_at driver-check-build "$W/drivers" check-build
test_cmd_eq '' requests driver-check-build run materialize

# Other cache metadata operations use the established archive map.
for command in add push unstage get put-staged; do
  label="cache-$command"
  clone_held "$label"
  tree="$W/$label"
  status=0
  args=(cache "$command")
  case $command in
    add) args+=("$W/map-source/.lake/outputs.jsonl") ;;
    unstage)
      mkdir "$tree/staged"
      cp "$W/map-source/.lake/outputs.jsonl" "$tree/staged/outputs.jsonl"
      args+=(staged)
      status=1 ;;
    get) args+=(--scope=fixture --service=not-a-configured-service); status=1 ;;
    put-staged)
      mkdir "$tree/staged"
      cp "$W/map-source/.lake/outputs.jsonl" "$tree/staged/outputs.jsonl"
      args+=(staged --scope=fixture --rev=deadbeef)
      status=1 ;;
  esac
  LAKE_CACHE_KEY=test:test LAKE_CACHE_ARTIFACT_ENDPOINT=http://127.0.0.1:1/artifacts \
    LAKE_CACHE_REVISION_ENDPOINT=http://127.0.0.1:1/revisions \
    status_is "$status" service_at "$label" "$tree" "${args[@]}"
  test_cmd_eq '' requests "$label" run materialize
  for mod in "${chain[@]}"; do held_only "$tree" "$mod"; done
done

# E-4: the real server sees all ileans when it starts, even though its stdin is already closed.
# The wrapper checks the files at process entry, not just after `lake serve` returns.
(
  with_toolchain server-toolchain
  export REAL_LEAN="$LAKE_REMOTE_EXEC_SYSROOT/bin/lean"
  rm "$W/server-toolchain/bin/lean"
  cat > "$W/server-toolchain/bin/lean" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} = --server ]]; then
  for file in A B C; do
    test -f ".lake/build/lib/lean/T/$file.ilean" || exit 97
  done
fi
exec "$REAL_LEAN" "$@"
SH
  chmod +x "$W/server-toolchain/bin/lean"
  clone_held serve
  LAKE_REMOTE_EXEC_LAZY=0 status_is 1 service_at serve-eager "$W/seed" serve </dev/null
  status_is 1 service_at serve "$W/serve" serve </dev/null
  test_cmd rm -f "$W/serve/.lake/build.lock"
  LAKE_KEPT_CHECKER=true status_is 1 service_at serve-no-fetch "$W/serve" serve </dev/null
  match_text 'Watchdog error' "$W/serve-no-fetch.stderr"
  test_cmd_eq '' requests serve-no-fetch
  test_exp ! -e "$W/serve/.lake/build.lock"
)
match_text 'Watchdog error' "$W/serve.stderr"
match_command serve-eager "$W/seed" serve "$W/serve"
test_cmd_eq '' requests serve run
test_cmd_eq $'lib/lean/T/A.ilean\nlib/lean/T/B.ilean\nlib/lean/T/C.ilean' materialized serve
files_match "$W/seed" "$W/serve" T.A:ilean T.B:ilean T.C:ilean
for mod in "${chain[@]}"; do held_only "$W/serve" "$mod" ilean; done

# The source keep of a module whose `.olean`, `.usage` and `.resolved` the service holds, its records
# in the layout before packs (a `.usekey` of their own), and whose import's `.olean` the service also holds. A writable
# cache makes the keep save its records. keep-reads.txt names each read of the module's own outputs on the keep's path
# and the fetch before it.
if [ "$OS" != Windows_NT ]; then (
  export LAKE_USAGE_CUTOFF=1 LAKE_USAGE_CUTOFF_KEEP=true LAKE_USAGE_CUTOFF_TRACE=1
  export LAKE_CACHE_DIR="$W/keep-reads-cache"
  tree="$W/keep-reads"
  stem="$tree/$OUT/B"
  make_chain "$tree"
  echo '-- red' >> "$tree/T/B.lean"
  remote_build keep-reads-seed "$tree" T.C
  usepack_part "$stem.usepack" k > "$stem.usekey"
  rm -f -- "$stem.usepack" "$stem.olean" "$stem.olean.hash" "$tree/$OUT/A.olean" "$tree/$OUT/A.olean.hash"
  for ext in olean usage resolved; do test_exp ! -e "$stem.$ext"; done
  held_only "$tree" T.A
  sed_i 's/^-- red$/-- tan/' "$tree/T/B.lean"
  LAKE_ARTIFACT_CACHE=true remote_build keep-reads "$tree" -v T.C
  match_text 'source keep: decision T.B kept' "$W/keep-reads.out"
  test_cmd_eq 'kept T.B' remote_results keep-reads kept
  no_match_pat '^T\.(B|C)!?$' <(module_runs keep-reads)
  # A is up to date (no decision of its own) and its `.olean` was held: only the keep's fetch of B's imports brings it.
  no_match_text 'usage cutoff: decision T.A' "$W/keep-reads.out"
  materialized keep-reads > "$W/keep-reads.fetched"
  match_pat '^lib/lean/T/A\.olean$' "$W/keep-reads.fetched"
  held_only "$tree" T.A olean
  held_only "$tree" T.B olean usage resolved
  mapping="$LAKE_CACHE_DIR/outputs/cutoff/$(dep_hash "$stem.trace").json"
  while read -r reader ext fetch; do
    echo "? $reader reads $ext after the fetch of $fetch"
    match_pat "^lib/lean/T/B\\.$ext\$" "$W/keep-reads.fetched"
    if [ "$reader" = Module.cacheUsageRecords ]; then
      if [ "$ext" = usage ]; then part=u; else part=v; fi
      descr=$("$PYTHON" -c 'import json, sys; print(json.load(open(sys.argv[1]))["data"][sys.argv[2]])' \
        "$mapping" "$part")
      test_cmd cmp "$LAKE_CACHE_DIR/artifacts/$descr" "$stem.$ext"
    fi
  done < <(grep -v '^#' keep-reads.txt)
); fi

# S-1/S-2/S-3: the sandbox drops the bridge environment. With no sandbox the
# child replays eagerly, so the exporter sees files without another module run.
if [ "$UNAME" = Linux ]; then
  with_toolchain
  export COMPARATOR_BWRAP="$HERE/../fake-bwrap.sh"
  for command in check comparator; do
    if [ "$command" = check ]; then
      fixture=check-audit args=(check) targets=(Solution) modules=(Solution)
      verdict='Lean default kernel accepts the solution'
    else
      fixture=challenge-def-hole args=(comparator --config config.json) targets=(Challenge Solution) modules=(Challenge Solution)
      verdict='Your solution is okay!'
    fi
    for mode in eager eager-unsandboxed sandbox unsandboxed; do
      label="$command-$mode"
      tree="$W/$label"
      mkdir "$tree"
      cp "$HERE/../$fixture/"*.lean "$HERE/../$fixture/"*.toml "$tree/"
      if [ "$command" = comparator ]; then cp "$HERE/../$fixture/config.json" "$tree/"; fi
      lake_at "$label-manifest" "$tree" resolve-deps
      setting=1
      [[ $mode != eager* ]] || setting=0
      LAKE_REMOTE_EXEC_LAZY=$setting remote_build "$label-build" "$tree" "${targets[@]}"
      [ "$setting" != 1 ] || assert_held "$label-build" "$tree" "${modules[@]}"
      extra=()
      [[ $mode != *unsandboxed ]] || extra=(--inadvisably-no-sandbox)
      LAKE_REMOTE_EXEC_LAZY=$setting service_at "$label" "$tree" "${args[@]}" "${extra[@]}"
      match_text "$verdict" <(cat "$W/$label.stdout" "$W/$label.stderr")
      if [ "$setting" = 1 ]; then
        reference="$W/$command-eager"
        [ "$mode" != unsandboxed ] || reference="$reference-unsandboxed"
        lazy_check sandbox-result "$reference" "$W/$label" "$reference" "$tree" "$LAKE_REMOTE_EXEC_SYSROOT"
        test_cmd_eq '' requests "$label" run
      fi
      if [ "$mode" = sandbox ]; then
        test_cmd_eq '' requests "$label"
        for mod in "${modules[@]}"; do
          match_pat "Built $mod([[:space:]]|$)" <(cat "$W/$label.stdout" "$W/$label.stderr")
          test_exp -f "$tree/.lake/build/lib/lean/$mod.olean"
        done
      elif [ "$mode" = unsandboxed ]; then
        for mod in "${modules[@]}"; do match_text "lib/lean/$mod.olean" <(materialized "$label"); done
        lazy_check same-outputs "$reference" "$tree" "${modules[@]}"
      fi
    done
  done
fi
