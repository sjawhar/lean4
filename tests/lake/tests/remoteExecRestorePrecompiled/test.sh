#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-keep.sh
source ../remoteCache/lib.sh
source "$HERE/../remoteExec/restore.sh"
use_base_lake
if [ -n "$BASE_LAKE" ]; then
  base_root=$(cd "$(dirname "$BASE_LAKE")/.." && pwd)
  cat > "$W/base-lake" <<EOF
#!/usr/bin/env bash
export LD_LIBRARY_PATH="$base_root/lib:$base_root/lib/lean\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
exec "$BASE_LAKE" "\$@"
EOF
  chmod +x "$W/base-lake"
  BASE_LAKE="$W/base-lake"
fi

native_check() { test_cmd "$PYTHON" "$HERE/native_check.py" "$@"; }


# A module of a library that precompiles its modules, restored from the shared Lake cache in service mode: the native
# action that compiles its C file takes the restored `.c` by path, and the service gets no request for the module.
# With the usage cutoff off and on.

# The service compiler adds debug information, so a service-built native cannot be mistaken for a cache hit.
NATIVE_CC=$(command -v cc)
export NATIVE_CC LAKE_REMOTE_EXEC_PATH=/usr/bin:/bin
if lld=$(command -v ld.lld); then
  LAKE_REMOTE_EXEC_PATH="$(dirname "$lld"):$LAKE_REMOTE_EXEC_PATH"
fi
printf '#!/bin/sh\nexec env -i PATH="$LAKE_REMOTE_EXEC_PATH" "$NATIVE_CC" "$@"\n' > "$W/cc"
printf '#!/bin/sh\nexec "%s" -g "-fdebug-prefix-map=$PWD=." "$@"\n' "$NATIVE_CC" > "$W/service-cc"
chmod +x "$W/cc" "$W/service-cc"
export LEAN_CC="$W/cc" LAKE_REMOTE_EXEC_CC="$W/service-cc"
export LAKE_REMOTE_EXEC_NATIVE_ID=restore-test-worker
printf '#!/bin/sh\nexit 1\n' > "$W/bad-cc"
chmod +x "$W/bad-cc"

# Paths are relative to a package tree. They are the paths Lake gives to the native facets.
obj=.lake/build/ir/P.c.o.export
seed_obj=.lake/build/ir/P/Seed.c.o.export
dyn=".lake/build/lib/lean/cutoff_P.$SHARED_LIB_EXT"
shared=".lake/build/lib/${LIB_PREFIX}cutoff_P.$SHARED_LIB_EXT"

native_mapping() { "$PYTHON" "$HERE/native_check.py" mapping "$MAPPINGS" "$1"; }

hide_native() {
  local name=$1 file=$2 mapping
  mapping=$(native_mapping "$file")
  test_exp -f "$mapping"
  mv "$mapping" "$W/$name.mapping"
}

restore_native() {
  local name=$1 file=$2
  mv "$W/$name.mapping" "$(native_mapping "$file")"
}

make_precompiled() {
  make_pkg "$1"
  local syslib="$LAKE_REMOTE_EXEC_SYSROOT/lib"
  cat >> "$1/lakefile.toml" <<TOML

[[lean_lib]]
name = "P"
globs = ["P", "P.Seed"]
precompileModules = true
weakLinkArgs = ["-L", "$syslib"]

[[lean_lib]]
name = "U"
weakLinkArgs = ["-L", "$syslib"]
TOML
  printf '/-! An ordinary dependency of the precompiled one. -/\ndef u : Nat := 1\n' > "$1/U.lean"
  mkdir -p "$1/P"
  printf 'def seed : Nat := 3\n' > "$1/P/Seed.lean"
  printf 'import U\n/-! A module whose library Lake loads while compiling its importer. -/\ndef p : Nat := u + 1\n' \
    > "$1/P.lean"
  printf 'import P\n/-! An importer that uses the precompiled module and its dependency. -/\ndef b : Nat := p + u\n' \
    > "$1/T/B.lean"
}

make_single_object() {
  make_pkg "$1"
  cat >> "$1/lakefile.toml" <<TOML

[[lean_lib]]
name = "P"
precompileModules = true
weakLinkArgs = ["-L", "$LAKE_REMOTE_EXEC_SYSROOT/lib"]
TOML
  printf 'def only : Nat := 7\n' > "$1/P.lean"
}

add_importers() {
  mkdir -p "$1/P"
  printf 'import P\nexample : p = 2 := rfl\n' > "$1/P/Use.lean"
  printf 'import P\nexample : p = 2 := rfl\n' > "$1/T/Use.lean"
}

compare_service_builds() {
  local first=$1 second=$2
  test_cmd diff <(fake_methods "$first" | sort) <(fake_methods "$second" | sort)
  test_cmd diff <(sort "$W/$first.requests.actions") <(sort "$W/$second.requests.actions")
  test_cmd "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/$second.jsonl" --unique \
    --same-as "$W/$first.jsonl:kind,target,result,action,outputs,exitCode,code"
  test_cmd "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/$first.jsonl" --unique \
    --same-as "$W/$second.jsonl:kind,target,result,action,outputs,exitCode,code"
}

for cutoff in ${RESTORE_CUTOFFS:-0 1}; do
  export LAKE_USAGE_CUTOFF=$cutoff
  s=c$cutoff
  echo "# usage cutoff $cutoff"
  export LAKE_REMOTE_EXEC_CC="$NATIVE_CC"
  make_precompiled "$W/push-$s"
  push_build "push-$s" "$W/push-$s" P
  for mod in P P.Seed U; do
    test_exp -f "$(mapping_of "$W/push-$s" "$mod")"
  done
  # The module-only case must miss native entries even if building P needed native dependencies.
  native_check retain-mappings "$MAPPINGS" "$(mapping_of "$W/push-$s" P)" \
    "$(mapping_of "$W/push-$s" P.Seed)" "$(mapping_of "$W/push-$s" U)"
  make_precompiled "$W/restore-$s"
  restore_build "restore-$s" "restore-$s" "$W/restore-$s" T.B:elabArts
  line_result "restore-$s" P bucket
  line_result "restore-$s" P.Seed bucket
  line_result "restore-$s" U bucket
  test_cmd "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/restore-$s.jsonl" --modules U,P,P.Seed,T.B --unique \
    --expect 'T.B:kind=lean,result=executed' \
    --expect 'P:c.o.export|P.Seed:c.o.export|U:c.o.export:kind=c,result=executed,outputs.o=digest'
  restore_check untouched "$W/restore-$s.requests" "$W/restore-$s" P P.Seed U
  for mod in P P.Seed U; do
    restore_check by-path "$W/restore-$s.requests" "$mod:c.o.export" "$W/restore-$s" "$W/push-$s" "$mod"
  done
  restore_check by-path "$W/restore-$s.requests" T.B "$W/restore-$s" "$W/push-$s" P
  export LAKE_REMOTE_EXEC_CC="$W/service-cc"

  # With no shared cache, even a compiler that cannot run must not prevent service-mode native builds.
  for compiler in good bad; do
    cc="$W/cc"
    [ "$compiler" = good ] || cc="$W/bad-cc"
    label="unset-$compiler-$s"
    make_precompiled "$W/$label"
    ( unset LAKE_REMOTE_EXEC_NATIVE_ID
      LEAN_CC="$cc" LAKE_CACHE_DIR="$W/$label.cache" FAKE_CAS="$W/$label.cas" \
        remote_build "$label" "$W/$label" T.B:elabArts +P:dynlib P:shared )
    native_check runs "$W/$label.requests" P:c.o.export 1
    native_check runs "$W/$label.requests" P.Seed:c.o.export 1
    native_check runs "$W/$label.requests" P:dynlib 1
    native_check runs "$W/$label.requests" cutoff/P:shared 1
    opt="unset-opt-$compiler-$s"
    make_precompiled "$W/$opt"
    LEAN_CC="$cc" LAKE_CACHE_DIR="$W/$opt.cache" FAKE_CAS="$W/$opt.cas" \
      remote_build "$opt" "$W/$opt" T.B:elabArts +P:dynlib P:shared
    compare_service_builds "$label" "$opt"
    if [ -n "$BASE_LAKE" ]; then
      base="base-$label"
      make_precompiled "$W/$base"
      ( unset LAKE_REMOTE_EXEC_NATIVE_ID
        LAKE="$BASE_LAKE" LEAN_CC="$cc" LAKE_CACHE_DIR="$W/$base.cache" FAKE_CAS="$W/$base.cas" \
          remote_build "$base" "$W/$base" T.B:elabArts +P:dynlib P:shared )
      compare_service_builds "$base" "$label"
    fi
  done

  # Populate every native facet and B with outputs from the client compiler.
  full="full-$s"
  make_precompiled "$W/$full"
  push_build "$full" "$W/$full" T.B:elabArts +P:dynlib P:shared
  for spec in "cutoff/+P:c.o.export|$obj" "cutoff/+P.Seed:c.o.export|$seed_obj" \
      "cutoff/+P:dynlib|$dyn" "cutoff/P:shared|$shared"; do
    IFS='|' read -r target file <<< "$spec"
    test_exp -f "$W/$full/$file"
    test_exp -f "$(native_mapping "$W/$full/$file")"
    native_check mapping-target "$(native_mapping "$W/$full/$file")" "$target"
  done
  native_check different-key "$W/$full/$dyn.trace" "$W/$full/$shared.trace"
  test_exp -f "$(mapping_of "$W/$full" T.B)"
  hit="native-hit-$s"
  make_precompiled "$W/$hit"
  restore_build "$hit" "$hit" "$W/$hit" T.B:elabArts +P:dynlib P:shared
  line_result "$hit" T.B bucket
  native_check same-key "$W/$full/$OUT/B.trace" "$W/$hit/$OUT/B.trace"
  for spec in "P:c.o.export=$obj" "P.Seed:c.o.export=$seed_obj" "P:dynlib=$dyn" "cutoff/P:shared=$shared"; do
    target=${spec%%=*}; file=${spec#*=}
    native_check runs "$W/$hit.requests" "$target" 0
    native_check no-materialize "$W/$hit.requests" "$W/$hit/$file"
    native_check same-file "$W/$full/$file" "$W/$hit/$file"
  done
  restore_check untouched "$W/$hit.requests" "$W/$hit" P P.Seed U T.B
  # A cache with native entries must not be consulted for natives when the opt-in identity is absent.
  for mod in P P.Seed U T.B; do
    mapping=$(mapping_of "$W/$full" "$mod")
    test_exp -f "$mapping"
    mv "$mapping" "$W/no-id-$mod-$s.mapping"
  done
  for file in "$obj" "$seed_obj" "$dyn" "$shared"; do
    mapping=$(native_mapping "$W/$full/$file")
    count_path "$(basename "$mapping")" "$SERVER_LOG" >> "$W/no-id-before-$s"
  done
  make_precompiled "$W/no-id-$s"
  ( unset LAKE_REMOTE_EXEC_NATIVE_ID
    restore_build "no-id-$s" "no-id-$s" "$W/no-id-$s" T.B:elabArts +P:dynlib P:shared )
  for file in "$obj" "$seed_obj" "$dyn" "$shared"; do
    mapping=$(native_mapping "$W/$full/$file")
    count_path "$(basename "$mapping")" "$SERVER_LOG" >> "$W/no-id-after-$s"
  done
  test_cmd diff "$W/no-id-before-$s" "$W/no-id-after-$s"
  compare_service_builds "unset-good-$s" "no-id-$s"
  for mod in P P.Seed U T.B; do
    mv "$W/no-id-$mod-$s.mapping" "$(mapping_of "$W/$full" "$mod")"
  done


  # The two uncached importers load different restored native libraries by path, not by promotion.
  add_importers "$W/$hit"
  restore_build "import-$s" "$hit" "$W/$hit" P.Use:elabArts T.Use:elabArts
  native_check input "$W/import-$s.requests" P.Use "$W/$hit/$dyn" "$W/$full/$dyn" path
  native_check input "$W/import-$s.requests" T.Use "$W/$hit/$shared" "$W/$full/$shared" path
  for target in P:c.o.export P.Seed:c.o.export P:dynlib cutoff/P:shared; do
    native_check runs "$W/import-$s.requests" "$target" 0
    case "$target" in
      P:c.o.export) file=$obj ;;
      P.Seed:c.o.export) file=$seed_obj ;;
      P:dynlib) file=$dyn ;;
      *) file=$shared ;;
    esac
    native_check no-materialize "$W/import-$s.requests" "$W/$hit/$file"
  done

  # Remove the plain native mappings and B's mapping; the service must build the natives and B.
  for spec in "object=$obj" "seed-object=$seed_obj" "dynamic=$dyn" "shared=$shared"; do
    hide_native "${spec%%=*}-$s" "$W/$full/${spec#*=}"
  done
  b_mapping=$(mapping_of "$W/$full" T.B)
  test_exp -f "$b_mapping"
  mv "$b_mapping" "$W/b-$s.mapping"
  miss="native-miss-$s"
  make_precompiled "$W/$miss"
  restore_build "$miss" "$miss" "$W/$miss" T.B:elabArts +P:dynlib P:shared -o "$W/$miss.outputs"
  for spec in "P:c.o.export=$obj" "P.Seed:c.o.export=$seed_obj" "P:dynlib=$dyn" "cutoff/P:shared=$shared"; do
    target=${spec%%=*}; file=${spec#*=}
    native_check runs "$W/$miss.requests" "$target" 1
    native_check record "$W/$full/$file" "$W/$miss/$file" "$W/$miss.cache" "$W/$miss.outputs"
  done
  native_check different-file "$W/$full/$obj" "$W/$miss/$obj"
  native_check input "$W/$miss.requests" T.B "$W/$miss/$shared" "$W/$full/$shared" digest

  for spec in "object=$obj" "seed-object=$seed_obj" "dynamic=$dyn" "shared=$shared"; do
    restore_native "${spec%%=*}-$s" "$W/$full/${spec#*=}"
  done
  # A failed compiler identity lookup is a miss, not a failed build.
  bad="bad-compiler-$s"
  make_precompiled "$W/$bad"
  LEAN_CC="$W/bad-cc" restore_build "$bad" "$bad" "$W/$bad" T.B:elabArts +P:dynlib P:shared
  compare_service_builds "$miss" "$bad"
  for spec in "object=$obj" "seed-object=$seed_obj" "dynamic=$dyn" "shared=$shared"; do
    hide_native "${spec%%=*}-$s" "$W/$full/${spec#*=}"
  done

  restore_build "miss-again-$s" "$miss" "$W/$miss" T.B:elabArts +P:dynlib P:shared
  for target in P:c.o.export P.Seed:c.o.export P:dynlib cutoff/P:shared; do
    native_check runs "$W/miss-again-$s.requests" "$target" 0
  done
  make_precompiled "$W/miss-fresh-$s"
  restore_build "miss-fresh-$s" "$miss" "$W/miss-fresh-$s" T.B:elabArts +P:dynlib P:shared
  for target in P:c.o.export P.Seed:c.o.export P:dynlib cutoff/P:shared; do
    native_check runs "$W/miss-fresh-$s.requests" "$target" 0
  done

  # Different worker compiler/linker and toolchain identities must not share service keys.
  printf '#!/bin/sh\nexec "%s" -g "-fdebug-prefix-map=$PWD=." "$@"\n' "$NATIVE_CC" > "$W/service-cc-other"
  chmod +x "$W/service-cc-other"
  for identity in compiler toolchain native path; do
    label="identity-$identity-$s"
    make_precompiled "$W/$label"
    if [ "$identity" = compiler ]; then
      LAKE_REMOTE_EXEC_CC="$W/service-cc-other" LAKE_CACHE_DIR="$W/$label.cache" FAKE_CAS="$W/$label.cas" \
        remote_build "$label" "$W/$label" +P:dynlib P:shared
    elif [ "$identity" = toolchain ]; then
      LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000002 \
        LAKE_CACHE_DIR="$W/$label.cache" FAKE_CAS="$W/$label.cas" \
        remote_build "$label" "$W/$label" +P:dynlib P:shared
    elif [ "$identity" = native ]; then
      LAKE_REMOTE_EXEC_NATIVE_ID=other-test-worker LAKE_CACHE_DIR="$W/$label.cache" FAKE_CAS="$W/$label.cas" \
        remote_build "$label" "$W/$label" +P:dynlib P:shared
    else
      LAKE_REMOTE_EXEC_PATH="$LAKE_REMOTE_EXEC_PATH:/usr/local/bin" \
        LAKE_CACHE_DIR="$W/$label.cache" FAKE_CAS="$W/$label.cas" \
        remote_build "$label" "$W/$label" +P:dynlib P:shared
    fi
    for file in "$obj" "$seed_obj" "$dyn" "$shared"; do
      native_check different-key "$W/$full/$file.trace" "$W/$label/$file.trace"
      native_check different-key "$W/$miss/$file.trace" "$W/$label/$file.trace"
    done
  done
  LAKE_CACHE_DIR="$W/$miss.cache" build_at "plain-after-$s" "$W/$miss" +P:dynlib P:shared
  for file in "$obj" "$seed_obj" "$dyn" "$shared"; do
    native_check same-file "$W/$full/$file" "$W/$miss/$file"
  done

  # A partial native hit cannot publish the service's library under the client's key.
  restore_native "object-$s" "$W/$full/$obj"
  restore_native "seed-object-$s" "$W/$full/$seed_obj"
  for spec in "dynamic|$dyn|P:dynlib|+P:dynlib" "shared|$shared|cutoff/P:shared|P:shared"; do
    IFS='|' read -r name file target build <<< "$spec"
    # The other library may be restored; the selected library is deliberately absent.
    if [ "$name" = shared ]; then restore_native "dynamic-$s" "$W/$full/$dyn"; fi
    test_exp -f "$(native_mapping "$W/$full/$obj")"
    if [ "$name" = shared ]; then
      test_exp -f "$(native_mapping "$W/$full/$seed_obj")"
      test_exp -f "$(native_mapping "$W/$full/$dyn")"
    fi
    label="partial-$name-$s"
    make_precompiled "$W/$label"
    restore_build "$label" "$label" "$W/$label" "$build" -o "$W/$label.outputs"
    native_check runs "$W/$label.requests" P:c.o.export 0
    native_check same-file "$W/$full/$obj" "$W/$label/$obj"
    if [ "$name" = shared ]; then
      native_check runs "$W/$label.requests" P.Seed:c.o.export 0
      native_check same-file "$W/$full/$seed_obj" "$W/$label/$seed_obj"
    fi
    native_check runs "$W/$label.requests" "$target" 1
    native_check unrecorded "$W/$full/$file" "$W/$label/$file" "$W/$label.cache" "$W/$label.outputs"
    native_check record "$W/$full/$file" "$W/$label/$file" "$W/$label.cache" "$W/$label.outputs"
    mkdir -p "$W/$label.saved"
    cp "$W/$label/$file" "$W/$label.saved/$(basename "$file")"
    restore_build "$label-again" "$label" "$W/$label" "$build"
    native_check runs "$W/$label-again.requests" "$target" 0
    native_check same-file "$W/$label.saved/$(basename "$file")" "$W/$label/$file"
  done

  # Both links consume the same single object; each still needs its own checked mapping.
  single="single-object-$s"
  make_single_object "$W/$single"
  push_build "$single" "$W/$single" +P:dynlib P:shared
  native_check different-key "$W/$single/$dyn.trace" "$W/$single/$shared.trace"
  for spec in "cutoff/+P:c.o.export|$obj" "cutoff/+P:dynlib|$dyn" "cutoff/P:shared|$shared"; do
    IFS='|' read -r target file <<< "$spec"
    test_exp -f "$(native_mapping "$W/$single/$file")"
    native_check mapping-target "$(native_mapping "$W/$single/$file")" "$target"
  done
  single_hit="single-object-hit-$s"
  make_single_object "$W/$single_hit"
  restore_build "$single_hit" "$single_hit" "$W/$single_hit" +P:dynlib P:shared
  test_cmd "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/$single_hit.jsonl" --unique \
    --expect 'P:c.o.export|P:dynlib|cutoff/P:shared:result=bucket'
  for spec in "P:c.o.export=$obj" "P:dynlib=$dyn" "cutoff/P:shared=$shared"; do
    target=${spec%%=*}; file=${spec#*=}
    native_check runs "$W/$single_hit.requests" "$target" 0
    native_check no-materialize "$W/$single_hit.requests" "$W/$single_hit/$file"
    native_check same-file "$W/$single/$file" "$W/$single_hit/$file"
    restore_check mark "$W/$single_hit/$file.trace"
  done
  rm -f "$MAPPINGS"/*.json
done
