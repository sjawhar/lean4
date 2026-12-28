#!/usr/bin/env bash
source ../common.sh

# A build that ends early must not leave an old trace next to newer files. When the inputs go back to those that the
# trace names, Lake would replay it, report success and hand other files to every importer. An old `.hash` file next to a
# newer file hides that change in the same way.
#
# OLD_TRACE_CASES selects cases (default: all of them).
read -ra CASES <<< "${OLD_TRACE_CASES:-file artifact service-lost outlived service compile cache object static shared \
  restored copied refilled service-restored full kept-copied kept-compile kept-service}"
selected() { [[ " ${CASES[*]} " == *" $1 "* ]]; }
./clean.sh
HERE=$(pwd)
W="$HERE/work"
mkdir -p "$W"

# Files that a lakefile builds: Lake ends after it wrote the file.
cp -r files "$W/"; chmod -R u+w "$W/files"
for target in file artifact; do
  selected "$target" || continue
  F="$W/files"
  rm -f "$F/die"
  echo one > "$F/in.txt"; test_run -d "$F" build "$target"
  echo two > "$F/in.txt"; touch "$F/die"
  test_status 9 -d "$F" build "$target"
  test_cmd_eq two cat "$F/.lake/build/$target.txt"
  rm "$F/die"
  echo one > "$F/in.txt"; test_run -d "$F" build "$target"
  test_cmd_eq one cat "$F/.lake/build/$target.txt"
done

if [ "$UNAME" != Linux ]; then
  echo "SKIPPED: ending Lake at each step of a module's build requires LD_PRELOAD"
  exit 0
fi
test_cmd cc -shared -fPIC -o "$W/die-at-step.so" DieAtStep.c -ldl
export LAKE_REMOTE_EXEC_CLIENT="$HERE/../remoteExec/fake_lean_remote.py"
export LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000001
export LAKE_REMOTE_EXEC_SYSROOT="$(lean --print-prefix)"

# start ROUTE: a tree whose module P is built with `p = 1`
start() {
  T="$W/$1/tree"
  export LAKE_CACHE_DIR="$W/$1/cache" FAKE_CAS="$W/$1/cas" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  export LAKE_REMOTE_EXEC_FALLBACK=fail
  unset LAKE_REMOTE_EXEC
  case "$1" in
    service*) export LAKE_REMOTE_EXEC=grpc://fake:1 ;;
    # The artifact cache would compare each file with its entry and hide the fault.
    compile | outlived | object | static | shared) export LAKE_ARTIFACT_CACHE=false ;;
  esac
  # The default: a build reads the artifact cache and does not write it.
  case "$1" in *restored | copied | refilled) unset LAKE_ARTIFACT_CACHE ;; esac
  mkdir -p "$T"
  printf 'name = "old"\n[[lean_lib]]\nname = "P"\n' > "$T/lakefile.toml"
  printf 'import P\n#eval IO.println s!"p is {p}"\n' > "$T/T.lean"
  source_says 1
  test_run -d "$T" build P
}
source_says() { printf 'def p : Nat := %s\n' "$1" > "$T/P.lean"; }
# back: the source goes back to `p = 1`, and an importer sees that after the next build
back() {
  source_says 1
  test_run -d "$T" build P
  (unset LAKE_REMOTE_EXEC; test_cmd_out 'p is 1' "$LAKE" -d "$T" env lean "$T/T.lean")
}

if selected service-lost; then
  # The service's answer is lost after its files are written.
  start service-lost
  source_says 2
  FAKE_LOSE_AFTER_WRITE=1 test_fails -d "$T" build P
  test_exp -e "$T/.lake/build/lib/lean/P.olean"
  back
fi

if selected outlived; then
  # Lake is killed during a compile, and the compiler goes on and writes its files. It holds the workspace's build lock,
  # so the next build must start only after them, and must not take them for its own.
  start outlived
  cat > "$T/P.lean" <<LEAN
def p : Nat := 2
#eval show IO Unit from do
  IO.FS.writeFile "$W/compiling" ""
  for _ in [0:3000] do
    if ← System.FilePath.pathExists "$W/go" then return
    IO.sleep 20
LEAN
  "$LAKE" -d "$T" build P > "$W/outlived-1.log" 2>&1 &
  lake=$!
  for _ in $(seq 3000); do [ ! -e "$W/compiling" ] || break; sleep 0.02; done
  test_exp -e "$W/compiling"
  kill -KILL "$lake"
  wait "$lake" || true
  source_says 1
  "$LAKE" -d "$T" build P > "$W/outlived-2.log" 2>&1 &
  lake=$!
  for _ in $(seq 500); do ! grep -qF 'waiting for another Lake process' "$W/outlived-2.log" || break; sleep 0.02; done
  match_text 'waiting for another Lake process' "$W/outlived-2.log"
  test_exp ! -e "$T/.lake/build/lib/lean/P.olean"
  touch "$W/go"
  wait "$lake"
  cat "$W/outlived-2.log"
  back
fi

# Lake ends at each step that it makes on the module's files, until a build makes fewer steps.
for route in service compile cache; do
  selected "$route" || continue
  start "$route"
  for step in $(seq 1 200); do
    source_says 2
    # Every build of `p = 2` gets its files on the route's way: from the service or a compile, or from the Lake cache.
    if [ "$route" != cache ]; then rm -rf "$LAKE_CACHE_DIR/outputs"; elif [ "$step" = 1 ]; then
      cp -r "$T" "$W/other"; test_run -d "$W/other" build P
    fi
    rc=0
    LD_PRELOAD="$W/die-at-step.so" DIE_IN="$T/.lake/build/" DIE_AT_STEP="$step" "$LAKE" -d "$T" build P \
      > "$W/$route-$step.log" 2>&1 || rc=$?
    [ "$rc" != 0 ] || break
    test_exp "$rc" = 137
    match_text 'ended at a change of' "$W/$route-$step.log"
    back
  done
  echo "$route: Lake ended at each of $((step - 1)) steps"
  test_exp "$rc" = 0
  test_exp "$step" -gt 5
done

# each_step NAME TARGET FILE: the same for one file of $T, whose content follows the text that `says` sets.
each_step() {
  says 1
  test_run -d "$T" build "$2"
  test_exp -f "$3"
  cp "$3" "$W/$1-1"
  for step in $(seq 1 50); do
    says 2
    rc=0
    LD_PRELOAD="$W/die-at-step.so" DIE_IN="$3" DIE_AT_STEP="$step" "$LAKE" -d "$T" build "$2" \
      > "$W/$1.log" 2>&1 || rc=$?
    [ "$rc" != 0 ] || break
    test_exp "$rc" = 137
    match_text 'ended at a change of' "$W/$1.log"
    says 1
    test_run -d "$T" build "$2"
    test_cmd cmp "$W/$1-1" "$3"
  done
  echo "$1: Lake ended at each of $((step - 1)) steps"
  test_exp "$rc" = 0
  test_exp "$step" -gt 3
  test_cmd_fails cmp -s "$W/$1-1" "$3"
}

if selected file; then
  T="$W/files"
  says() { echo "$1" > "$T/in.txt"; }
  each_step file file "$T/.lake/build/file.txt"
fi

# Native files. Executables go through the same builder as libraries.
for native in object static shared; do
  selected "$native" || continue
  start "$native"
  says() { source_says "$1"; }
  case "$native" in
    object) target=P:static file=ir/P.c.o.export ;;
    static) target=P:static file=lib/libold_P.a ;;
    shared) target=P:shared file="lib/libold_P.$SHARED_LIB_EXT" ;;
  esac
  each_step "$native" "$target" "$T/.lake/build/$file"
done

# Lake ends at each step of a restore of `p = 2`, and the same source is built again.
#   restored, service-restored: over the files of `p = 1`, by hard links, without and with the build service
#   copied: the same, but the cache cannot be linked
#   refilled: as copied, but the files of `p = 2` were removed and their traces are still there
for route in restored service-restored copied refilled; do
  selected "$route" || continue
  start "$route"
  test_run -d "$T" build P:static
  source_says 2
  other="$W/$route/other"
  cp -r "$T" "$other"
  LAKE_ARTIFACT_CACHE=true test_run -d "$other" build P:static
  files="lib/lean/P.olean lib/lean/P.ilean ir/P.c ir/P.c.o.export lib/libold_P.a"
  if [ "$route" = refilled ]; then
    test_run -d "$T" build P:static
    (cd "$T/.lake/build"; rm $files)
  fi
  cp -a "$T/.lake" "$W/$route/before"
  for step in $(seq 1 200); do
    rm -rf "$T/.lake"
    cp -a "$W/$route/before" "$T/.lake"
    rc=0
    case "$route" in copied | refilled) export NO_LINKS=1 ;; *) unset NO_LINKS ;; esac
    LD_PRELOAD="$W/die-at-step.so" DIE_IN="$T/.lake/build/" DIE_AT_STEP="$step" "$LAKE" -d "$T" build P:static \
      > "$W/$route-$step.log" 2>&1 || rc=$?
    if [ "$rc" != 0 ]; then
      test_exp "$rc" = 137
      match_text 'ended at a change of' "$W/$route-$step.log"
      test_run -d "$T" build P:static
    fi
    for file in $files; do test_cmd cmp "$other/.lake/build/$file" "$T/.lake/build/$file"; done
    [ "$rc" != 0 ] || break
  done
  echo "$route: Lake ended at each of $((step - 1)) steps"
  test_exp "$rc" = 0
  test_exp "$step" -gt 5
done

# The disk has no room for the last bytes of a copied file, which are written only when the file is closed.
if selected full; then
  start full
  olean="$T/.lake/build/lib/lean/P.olean"
  unset LAKE_ARTIFACT_CACHE
  cp "$olean" "$W/full/P.olean"
  rm -f "$olean"
  size=$(wc -c < "$W/full/P.olean")
  test_exp $((size % 4096)) != 0
  (
    trap '' XFSZ
    ulimit -f $((size / 4096 * 4))
    NO_LINKS=1 LD_PRELOAD="$W/die-at-step.so" DIE_IN="$T/.lake/build/" test_fails -d "$T" build P
  )
  test_run -d "$T" build P
  test_cmd cmp "$W/full/P.olean" "$olean"
fi

# Only the trace of a module says that a checker kept its files for imports other than those of their compile. Lake ends
# at each step on the files of such a module. A build that excludes the module from kept files must then not take them,
# also with `--old`, which takes files that have no trace by their time. That build is local: the service's builds do not
# use the time.
#   kept-copied: the kept files are restored from the Lake cache, which cannot be linked
#   kept-compile, kept-service: the module is built over its kept files, here and by the service
for route in kept-copied kept-compile kept-service; do
  selected "$route" || continue
  T="$W/$route/tree"
  export LAKE_CACHE_DIR="$W/$route/cache" FAKE_CAS="$W/$route/cas" LAKE_USAGE_CUTOFF=1 LAKE_RESTORE_ARTIFACTS=true
  export LAKE_REMOTE_EXEC_FALLBACK=fail
  unset LAKE_REMOTE_EXEC NO_LINKS
  if [ "$route" = kept-copied ]; then export LAKE_ARTIFACT_CACHE=true; else export LAKE_ARTIFACT_CACHE=false; fi
  mkdir -p "$T/P"
  printf 'name = "kept"\n[[lean_lib]]\nname = "P"\n' > "$T/lakefile.toml"
  printf 'import P.A\ntheorem B.ok : A.w = 0 := by unfold A.w; rfl\n' > "$T/P/B.lean"
  imports() { printf 'def A.w : Nat := %s - %s\n' "$1" "$1" > "$T/P/A.lean"; }
  imports 1
  test_run -d "$T" build P.B
  imports 2
  LAKE_KEPT_CHECKER="$HERE/../keptCheck/stub.sh" STUB_LOG="$W/$route/checker.log" test_out 'Checked P.B' -d "$T" build P.B
  test_cmd grep -q '"kf"' "$T/.lake/build/lib/lean/P/B.trace"
  mv "$T/.lake" "$W/$route/kept"
  case "$route" in
    kept-copied) export NO_LINKS=1; unset LAKE_ARTIFACT_CACHE ;;
    kept-compile) imports 3 ;;
    kept-service) imports 3; export LAKE_REMOTE_EXEC=grpc://fake:1 ;;
  esac
  echo P.B > "$W/$route/exclude"
  for step in $(seq 1 100); do
    rm -rf "$T/.lake"
    [ "$route" = kept-copied ] || cp -a "$W/$route/kept" "$T/.lake"
    exited=0
    LD_PRELOAD="$W/die-at-step.so" DIE_IN=/P/B. DIE_AT_STEP="$step" "$LAKE" -d "$T" build P.B \
      > "$W/$route-$step.log" 2>&1 || exited=$?
    if [ "$exited" != 0 ]; then
      test_exp "$exited" = 137
      match_text 'ended at a change of' "$W/$route-$step.log"
    fi
    (unset LAKE_REMOTE_EXEC; LAKE_KEPT_EXCLUDE="$W/$route/exclude" test_run -d "$T" build P.B --old)
    test_exp -f "$T/.lake/build/lib/lean/P/B.olean"
    test_cmd_fails cmp -s "$W/$route/kept/build/lib/lean/P/B.olean" "$T/.lake/build/lib/lean/P/B.olean"
    [ "$exited" != 0 ] || break
  done
  echo "$route: Lake ended at each of $((step - 1)) steps"
  test_exp "$exited" = 0
  test_exp "$step" -gt 5
done
