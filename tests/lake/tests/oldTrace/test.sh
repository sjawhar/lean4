#!/usr/bin/env bash
source ../common.sh

# A build that ends early must not leave an old trace next to newer files. When the inputs go back to those that the
# trace names, Lake would replay it, report success and hand other files to every importer. An old `.hash` file next to a
# newer file hides that change in the same way.
#
# OLD_TRACE_CASES selects cases (default: all of them).
read -ra CASES <<< "${OLD_TRACE_CASES:-file artifact service-lost outlived service compile cache object static \
  shared restored copied refilled service-restored plain-restored postponed-restored promoted full held-build held-read \
  held-together held-copied kept-copied kept-compile kept-service kept-service-restored kept-promoted \
  kept-retired}"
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
    service* | plain-restored) export LAKE_REMOTE_EXEC=grpc://fake:1 ;;
    held-copied) export LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_LAZY=1 ;;
    held*) export LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_LAZY=1 LAKE_ARTIFACT_CACHE=false ;;
    # The artifact cache would compare each file with its entry and hide the fault.
    compile | outlived | object | static | shared) export LAKE_ARTIFACT_CACHE=false ;;
  esac
  # The default: a build reads the artifact cache and does not write it.
  case "$1" in *restored | copied | refilled) unset LAKE_ARTIFACT_CACHE ;; esac
  mkdir -p "$T"
  printf 'name = "old"\n[[lean_lib]]\nname = "P"\n' > "$T/lakefile.toml"
  [ "$1" != postponed-restored ] || echo 'leanOptions = {compiler.postponeCompile = true}' >> "$T/lakefile.toml"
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
#   plain-restored: as service-restored, but the object file is one that a build without the service cached. Lake looks
#     for such a file only when a shared cache is set; this one does not answer. The next build is one without the
#     service: it trusts the `.hash` file, where a build with the service reads the object file
#   copied: as restored, but the cache cannot be linked
#   refilled: as copied, but the files of `p = 2` were removed and their traces are still there
#   postponed-restored: as restored, but the library postpones code generation. A file that is no `module` still has its
#     `.c` from its compile
for route in restored service-restored plain-restored copied refilled postponed-restored; do
  selected "$route" || continue
  unset LAKE_CONFIG LAKE_REMOTE_CACHE
  start "$route"
  if [ "$route" = plain-restored ]; then
    printf '[[cache.service]]\nname = "down"\ntype = "s3"\n%s\n%s\n' 'artifactEndpoint = "http://127.0.0.1:9/a0"' \
      'revisionEndpoint = "http://127.0.0.1:9/r0"' > "$W/$route/config.toml"
    export LAKE_CONFIG="$W/$route/config.toml" LAKE_REMOTE_CACHE=down
  fi
  test_run -d "$T" build P:static
  source_says 2
  other="$W/$route/other"
  cp -r "$T" "$other"
  (
    if [ "$route" = plain-restored ]; then unset LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE; fi
    LAKE_ARTIFACT_CACHE=true test_run -d "$other" build P:static
  )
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
      (
        if [ "$route" = plain-restored ]; then unset LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE; fi
        test_run -d "$T" build P:static
      )
    fi
    for file in $files; do test_cmd cmp "$other/.lake/build/$file" "$T/.lake/build/$file"; done
    [ "$rc" != 0 ] || break
  done
  echo "$route: Lake ended at each of $((step - 1)) steps"
  test_exp "$rc" = 0
  test_exp "$step" -gt 5
  if [ "$route" = plain-restored ]; then test_cmd_fails grep -q '"remote"' "$T/.lake/build/ir/P.c.o.export.trace"; fi
done
unset LAKE_CONFIG LAKE_REMOTE_CACHE

# A promotion shows none of Lean's messages, so the trace that it writes must have those of the compile. P has a
# `sorry`. The service was down when Lake took P as it is, and the request for P's importer then makes the service build
# P too. Each row is another way that this can go: CUTOFF-WAY. After it, a build of P with `--wfail` must show the
# warning, on the service and here, and P can be archived.
#   by-path: the service refuses the text of P that the request has, once
#   lost, by-path-lost: a download of P's files gets no answer, so the build starts the promotion again
#   cached: the Lake cache has the service's P
#   cached-silent: the entry of the Lake cache has no messages, so those of the old trace stay
#   cached-fixed: P has no `sorry` any more, and the Lake cache has the service's P. No build may show the old warning
if selected promoted; then
  for row in 1-plain 1-by-path 1-lost 1-by-path-lost 1-cached 0-plain 0-lost 0-cached 1-cached-silent 0-cached-silent \
      1-cached-fixed; do
    echo "== promoted: $row"
    T="$W/$row/tree"
    export LAKE_CACHE_DIR="$W/$row/cache" FAKE_CAS="$W/$row/cas" FAKE_LOG="$W/$row/requests" FAKE_DOWN_FILE="$W/$row/down"
    export LAKE_USAGE_CUTOFF="${row%%-*}" LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=true
    export LAKE_REMOTE_EXEC_FALLBACK=wait
    unset LAKE_REMOTE_EXEC
    mkdir -p "$T"
    printf 'name = "old"\n[[lean_lib]]\nname = "P"\nroots = ["P", "Q"]\n' > "$T/lakefile.toml"
    echo 'theorem p : 1 = 2 := sorry' > "$T/P.lean"
    printf 'import P\ntheorem q : 1 = 2 := p\n' > "$T/Q.lean"
    test_run -d "$T" build +P
    # So that the test can tell these messages from those of the service's compile
    sed_i 's/declaration uses/old trace: &/' "$T/.lake/build/lib/lean/P.trace"
    if [[ "$row" = *-fixed ]]; then
      echo 'theorem p : 1 = 1 := rfl' > "$T/P.lean"
      printf 'import P\ntheorem q : 1 = 1 := p\n' > "$T/Q.lean"
    fi
    export LAKE_REMOTE_EXEC=grpc://fake:1
    if [[ "$row" = *-cached* ]]; then
      export LAKE_ARTIFACT_CACHE=true
      cp -r "$T" "$W/$row/other"
      rm -r "$W/$row/other/.lake/build"
      test_run -d "$W/$row/other" build +P
      if [[ "$row" = *-silent ]]; then
        "${PYTHON:-python3}" - "$LAKE_CACHE_DIR/outputs" << 'EOF'
import json, pathlib, sys
silenced = 0
for path in pathlib.Path(sys.argv[1]).rglob("*.json"):
    entry = json.loads(path.read_text())
    if entry.pop("log", None):
        path.write_text(json.dumps(entry))
        silenced += 1
sys.exit(silenced == 0)
EOF
      fi
      rm "$FAKE_LOG"
    fi
    touch "$FAKE_DOWN_FILE"
    (
      [[ "$row" != *-by-path* ]] || export FAKE_ERROR_TARGET=P:INVALID FAKE_ERROR_ONCE=1
      [[ "$row" != *-lost ]] || export FAKE_MATERIALIZE_FAIL=UNAVAILABLE:/P.olean FAKE_MATERIALIZE_FAIL_ONCE=1
      (sleep 3; rm "$FAKE_DOWN_FILE") &
      # Lake takes P as it is before it promotes it
      if [[ "$row" = *-fixed ]]; then test_run -d "$T" build +Q; else test_out 'Replayed P' -v -d "$T" build +Q; fi
      wait
    )
    # Each row went its own way
    case "$row" in
      *-cached*) test_cmd_fails grep -q '"target": "P"' "$FAKE_LOG" ;;
      *) test_cmd grep -q '"target": "P"' "$FAKE_LOG" ;;
    esac
    case "$row" in *-by-path*) test_exp -e "$FAKE_CAS.errored-P" ;; esac
    case "$row" in *-lost) test_exp -e "$FAKE_CAS.mfailed-%2FP.olean" ;; esac
    case "$row" in
      *-by-path) test_exp ! -e "$T/.lake/build/lib/lean/P.trace" ;;
      *-fixed) test_cmd_fails grep 'declaration uses' "$T/.lake/build/lib/lean/P.trace" ;;
      *)
        test_cmd grep -q '"remote"' "$T/.lake/build/lib/lean/P.trace"
        if [[ "$row" = *-silent ]]; then
          test_cmd grep -q 'old trace:' "$T/.lake/build/lib/lean/P.trace"
        else
          test_cmd_fails grep 'old trace:' "$T/.lake/build/lib/lean/P.trace"
        fi
        ;;
    esac
    mv "$T/.lake" "$W/$row/after"
    after() {
      rm -rf "$T/.lake"
      cp -a "$W/$row/after" "$T/.lake"
    }
    for place in service here; do
      for old in "" --old; do
        # Lake writes no trace for these files, and `--old` takes files that have none by their time, without a message
        [ "$row$old" != 1-by-path--old ] || continue
        after
        (
          [ "$place" = service ] || unset LAKE_REMOTE_EXEC
          if [[ "$row" = *-fixed ]]; then test_run -d "$T" build +P --wfail $old; else
            test_err 'declaration uses `sorry`' -d "$T" build +P --wfail $old
          fi
        )
      done
    done
    after
    test_run -d "$T" build +P:ltar
  done
  unset LAKE_USAGE_CUTOFF FAKE_DOWN_FILE FAKE_LOG
fi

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

# The build service holds the files of a lazy build, and Lake fetches them later. Lake ends at each step of a fetch.
#   held-build, held-read, held-together: a missing file still has a `.hash`, of other bytes. A build of the file fetches
#     it, or a program that reads P, or one that reads two modules, whose files come together
#   held-copied: the file comes from the Lake cache, which cannot be linked
for route in held-build held-read held-together held-copied; do
  selected "$route" || continue
  start "$route"
  mkdir "$T/P"
  echo 'def q : Nat := 1' > "$T/P/Q.lean"
  [ "$route" != held-together ] || sed_i '1a import P.Q' "$T/T.lean"
  test_run -d "$T" build P +P.Q
  test_exp ! -e "$T/.lake/build/lib/lean/P.olean"
  other="$W/$route/other"
  cp -r "$T" "$other"
  if [ "$route" = held-copied ]; then export LAKE_ARTIFACT_CACHE=true; fi
  LAKE_REMOTE_EXEC_LAZY=0 test_run -d "$other" build P +P.Q
  if [ "$route" = held-copied ]; then unset LAKE_ARTIFACT_CACHE; fi
  case "$route" in
    held-together) files="P.olean P/Q.olean" builds=(+P:olean +P.Q:olean) ;;
    *) files=P.olean builds=(+P:olean) ;;
  esac
  if [ "$route" != held-copied ]; then
    for file in $files; do printf 0123456789abcdef > "$T/.lake/build/lib/lean/$file.hash"; done
  fi
  cp -a "$T/.lake" "$W/$route/before"
  for step in $(seq 1 100); do
    rm -rf "$T/.lake"
    cp -a "$W/$route/before" "$T/.lake"
    case "$route" in
      held-read | held-together) fetch=(env lean "$T/T.lean") ;;
      *) fetch=(build "${builds[@]}") ;;
    esac
    if [ "$route" = held-copied ]; then export NO_LINKS=1; else unset NO_LINKS; fi
    rc=0
    LD_PRELOAD="$W/die-at-step.so" DIE_IN="$T/.lake/build/" DIE_AT_STEP="$step" "$LAKE" -d "$T" "${fetch[@]}" \
      > "$W/$route-$step.log" 2>&1 || rc=$?
    if [ "$rc" != 0 ]; then
      test_exp "$rc" = 137
      match_text 'ended at a change of' "$W/$route-$step.log"
      test_run -d "$T" "${fetch[@]}"
    fi
    for file in $files; do test_cmd cmp "$other/.lake/build/lib/lean/$file" "$T/.lake/build/lib/lean/$file"; done
    # A reader can leave an empty `.hash` file. A build does not trust that one, and writes it again
    test_run -d "$T" build "${builds[@]}"
    for file in $files; do
      if [ -e "$T/.lake/build/lib/lean/$file.hash" ]; then
        test_cmd cmp "$other/.lake/build/lib/lean/$file.hash" "$T/.lake/build/lib/lean/$file.hash"
      fi
    done
    [ "$rc" != 0 ] || break
  done
  echo "$route: Lake ended at each of $((step - 1)) steps"
  test_exp "$rc" = 0
  test_exp "$step" -gt 1
done
unset LAKE_REMOTE_EXEC_LAZY NO_LINKS

# Only the trace of a module says that a checker kept its files for imports other than those of their compile. Lake ends
# at each step on the files of such a module. A build that excludes the module from kept files must then not take them,
# also with `--old`, which takes files that have no trace by their time. That build is local: the service's builds do not
# use the time.
#   kept-copied: the kept files are restored from the Lake cache, which cannot be linked
#   kept-compile, kept-service: the module is built over its kept files, here and by the service
#   kept-service-restored: the service's build of the module is restored from the Lake cache over its kept files
#   kept-promoted: the service comes back after P.B was taken as it is. The request for its importer then makes the
#     service build P.B from the path of its source, and those files replace the kept ones. Before the steps, those files
#     never come: the service writes them, so Lake need not take a step between its change of the trace and the first one
#   kept-retired: Lake does not end early. The service lost the kept file, and cannot make it again from today's imports,
#     so Lake no longer trusts the record in the trace
# In the last two cases, P.B has a `sorry`. When the import has its first text again, the usage cutoff can accept the files
# that are there, and a build with `--wfail` must still see the warning.
for route in kept-copied kept-compile kept-service kept-service-restored kept-promoted kept-retired; do
  selected "$route" || continue
  T="$W/$route/tree"
  export LAKE_CACHE_DIR="$W/$route/cache" FAKE_CAS="$W/$route/cas" LAKE_USAGE_CUTOFF=1 LAKE_RESTORE_ARTIFACTS=true
  export LAKE_REMOTE_EXEC_FALLBACK=fail
  unset LAKE_REMOTE_EXEC NO_LINKS
  if [ "$route" = kept-copied ]; then export LAKE_ARTIFACT_CACHE=true; else export LAKE_ARTIFACT_CACHE=false; fi
  mkdir -p "$T/P"
  if [ "$route" = kept-promoted ]; then cp promoted.lean "$T/lakefile.lean"; else
    printf 'name = "kept"\n[[lean_lib]]\nname = "P"\n' > "$T/lakefile.toml"
  fi
  printf 'import P.A\ntheorem B.ok : A.w = 0 := by unfold A.w; rfl\n' > "$T/P/B.lean"
  case "$route" in kept-promoted | kept-retired) echo 'theorem B.open : A.w = 1 := sorry' >> "$T/P/B.lean" ;; esac
  printf 'import P.B\n' > "$T/P/C.lean"
  imports() { printf 'def A.w : Nat := %s - %s\n' "$1" "$1" > "$T/P/A.lean"; }
  imports 1
  if [ "$route" = kept-retired ]; then LAKE_REMOTE_EXEC=grpc://fake:1 test_run -d "$T" build P.B; else
    test_run -d "$T" build P.B
  fi
  imports 2
  LAKE_KEPT_CHECKER="$HERE/../keptCheck/stub.sh" STUB_LOG="$W/$route/checker.log" test_out 'Checked P.B' -d "$T" build P.B
  test_cmd grep -q '"kf"' "$T/.lake/build/lib/lean/P/B.trace"
  mv "$T/.lake" "$W/$route/kept"
  kept="$W/$route/kept/build/lib/lean/P/B.olean"
  target=P.B
  case "$route" in
    kept-copied) export NO_LINKS=1; unset LAKE_ARTIFACT_CACHE ;;
    kept-compile) imports 3 ;;
    kept-service) imports 3; export LAKE_REMOTE_EXEC=grpc://fake:1 ;;
    kept-service-restored)
      imports 3
      export LAKE_REMOTE_EXEC=grpc://fake:1
      cp -r "$T" "$W/$route/other"
      LAKE_ARTIFACT_CACHE=true test_run -d "$W/$route/other" build P.B
      unset LAKE_ARTIFACT_CACHE
      ;;
    kept-promoted)
      target=promoted
      export LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_FALLBACK=local
      export FAKE_INLINE_SOURCE_PATH=0 FAKE_DOWN_FILE="$W/$route/down"
      ;;
  esac
  echo P.B > "$W/$route/exclude"
  # not_kept: a build that excludes P.B from kept files does not take them
  not_kept() {
    (unset LAKE_REMOTE_EXEC; LAKE_KEPT_EXCLUDE="$W/$route/exclude" test_run -d "$T" build P.B --old)
    test_exp -f "$T/.lake/build/lib/lean/P/B.olean"
    test_cmd_fails cmp -s "$kept" "$T/.lake/build/lib/lean/P/B.olean"
  }
  # still_warns DIR: with the build files in DIR and the first text of the import, a build shows the warning of the `sorry`
  still_warns() {
    rm -rf "$T/.lake"
    mv "$1" "$T/.lake"
    imports 1
    (unset LAKE_REMOTE_EXEC; test_err 'declaration uses `sorry`' -d "$T" build P.B --wfail)
    imports 2
  }
  if [ "$route" = kept-retired ]; then
    cp -a "$W/$route/kept" "$T/.lake"
    lost="$(sha256sum "$kept" | cut -d' ' -f1)/$(wc -c < "$kept")"
    LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_LAZY=1 FAKE_DROP_ONCE="$lost" test_fails -d "$T" build P.C \
      > "$W/$route.log"
    match_text 'P.B: cannot recover' "$W/$route.log"
    test_cmd cmp "$kept" "$T/.lake/build/lib/lean/P/B.olean"
    cp -a "$T/.lake" "$W/$route/left"
    not_kept
    still_warns "$W/$route/left"
    continue
  fi
  if [ "$route" = kept-promoted ]; then
    cp -a "$W/$route/kept" "$T/.lake"
    touch "$FAKE_DOWN_FILE"
    FAKE_MATERIALIZE_FAIL=INTERNAL:/P/B.olean test_fails -d "$T" build "$target" > "$W/$route.log"
    match_text 'P.B: materializing failed' "$W/$route.log"
    test_cmd cmp "$kept" "$T/.lake/build/lib/lean/P/B.olean"
    cp -a "$T/.lake" "$W/$route/left"
    not_kept
    still_warns "$W/$route/left"
  fi
  for step in $(seq 1 100); do
    rm -rf "$T/.lake"
    [ "$route" = kept-copied ] || cp -a "$W/$route/kept" "$T/.lake"
    [ "$route" != kept-promoted ] || touch "$FAKE_DOWN_FILE"
    exited=0
    LD_PRELOAD="$W/die-at-step.so" DIE_IN=/P/B. DIE_AT_STEP="$step" "$LAKE" -d "$T" build "$target" \
      > "$W/$route-$step.log" 2>&1 || exited=$?
    if [ "$exited" != 0 ]; then
      test_exp "$exited" = 137
      match_text 'ended at a change of' "$W/$route-$step.log"
    fi
    not_kept
    [ "$exited" != 0 ] || break
  done
  echo "$route: Lake ended at each of $((step - 1)) steps"
  test_exp "$exited" = 0
  test_exp "$step" -gt 5
  unset FAKE_INLINE_SOURCE_PATH FAKE_DOWN_FILE
done
