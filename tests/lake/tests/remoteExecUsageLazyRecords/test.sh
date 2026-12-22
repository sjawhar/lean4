#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh

# LINUX-2693: the cutoff records of a module that Lake takes from the build service stay with the service until a
# decision reads them. Its pack (`doc/dev/usepack.md`) names them by the service's digests: always its `.resolved`, and
# its `.usage` and the key's importer views (`usekey.views`) when the outputs hold the compile's part of the usage key
# (`usekey.part`), so that Lake makes the key without them (format 6: its importers' keys read their own parts and the
# heads in its key, `doc/dev/usekey.md`). A record is fetched by its digest when a decision reads it, and one that
# cannot be fetched makes that module compile.
#
# The package: T.A (no import), T.B (imports T.A, uses `a`), M (a module-system file), T.C (imports M). A seed tree
# builds every action, so that the service's action cache holds them; the tree `cached` is then built from nothing.
# Cases (CASES, default all):
#   a  the all-cached build of `cached` fetched no `.resolved`, and no `.usage` and no importer view once the outputs
#      hold the key part, also not M's: T.C's key takes M's binding from M's key and its rows from its own part. Each
#      pack names the records it does not hold by the digests of its trace's service record, and holds the others.
#   b  an edit of T.A that T.B does not use: T.A compiles and T.B is kept, as when its records were in its pack; T.B's
#      `.resolved` is fetched, since T.A's provides changed; T.A's views come with its outputs, since it had outputs
#      from before (its importers are about to be decided), and no other view comes: the views T.B's decision reads,
#      which a fetch at that decision would also have brought (the control that the count of views in a sees them);
#      T.C's records are not fetched.
#   c  the same edit after the service lost T.B's `.resolved`, the same edit while the service is down (fallback
#      `local`), and the same edit in a build with no service: T.B compiles rather than being kept, and the build
#      succeeds.
#   d  a fresh tree that `cached`'s Lake cache restores (packs with digests, through the cache) decides as in b; a pack
#      of format 1 is refused, with a warning, so its module compiles.
#   e  the usage index entry that the all-cached build wrote for T.B names T.B's compact usage record by the service's
#      digest (the line `lake-compact-ref 1 <sha256>/<size>`), the digest of its trace's service record; when the
#      service declares no `usage.compact` (no compile writes one yet), the entry holds the record Lake made.
#   f  a fresh tree with the edit of b, built from a copy of `cached`'s Lake cache: T.B is restored from the usage index,
#      whose pre-filter fetched T.B's compact record by its digest when the index names it so.
#   g  the same after the service lost T.B's compact record: the lookup cannot read the record, so it is a miss (it does
#      not read the `.usage` instead), and T.B compiles. It needs a `usage.compact` output, and says so when there is none.
#   h  remoteExecUsageKeep's outage recovery with the artifact cache on (this test's setting): the same edit during an
#      outage (fallback `local`) compiles T.B here; once the service is back, a build compiles nothing here, and the
#      build after another unused edit keeps T.B again.
: "${CASES=a b c d e f g h}"
want() { case " $CASES " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

make_lazy() {
  make_pkg "$1"
  printf '\n[[lean_lib]]\nname = "M"\n' >> "$1/lakefile.toml"
  write_a "$1"
  printf 'import T.A\n/-! A plain user of `a`. -/\ndef b : Nat := a + 1\n' > "$1/T/B.lean"
  printf 'module\n/-! A module-system source. -/\npublic def m : Nat := 2\n' > "$1/M.lean"
  printf 'import M\n/-! A plain importer of the module-system file `M`. -/\ndef c : Nat := m + 1\n' > "$1/T/C.lean"
}
targets=(T.B T.C)
mods=(M T.A T.B T.C)

# fetches LABEL TREE: for each record of each module, how many times the build LABEL materialized it with the module's
# outputs (`eager`) and fetched it by its digest (`fetched`)
fetches() {
  "$PYTHON" "$RECORD_CHECK" fetches "$W/$1.requests" "$2" "${mods[@]}"
}

# compact_fetches LABEL TREE MOD...: as fetches, for each module's compact usage record
compact_fetches() {
  local label=$1 tree=$2
  shift 2
  "$PYTHON" "$RECORD_CHECK" fetches --ext=usage.compact "$W/$label.requests" "$tree" "$@"
}

# recorded STEM EXT: the digest of the module's record EXT in its trace's service record
recorded() {
  "$PYTHON" -c 'import json, sys; print(json.load(open(sys.argv[1]))["remote"]["outputs"][sys.argv[2]]["digest"])' \
    "$1.trace" "$2"
}

# compiled LABEL TARGET...: the build LABEL took each TARGET from a service compile, run now (`executed`) or found in the
# action cache (`cached`: an earlier case ran the same action)
compiled() {
  local label=$1 t
  shift
  remote_results "$label" > "$W/$label.results"
  for t in "$@"; do match_pat "^(executed|cached) ${t//./\\.}\$" "$W/$label.results"; done
}

export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
make_lazy "$W/seed"
LAKE_CACHE_DIR="$W/seed-cache" remote_build seed "$W/seed" "${targets[@]}"
test_cmd_eq $'executed M\nexecuted T.A\nexecuted T.B\nexecuted T.C' remote_results seed
make_lazy "$W/cached"
LAKE_CACHE_DIR="$W/cached-cache" remote_build cached "$W/cached" "${targets[@]}"
test_cmd_eq $'cached M\ncached T.A\ncached T.B\ncached T.C' remote_results cached
cp -r "$W/cached-cache" "$W/restored-cache"
cp -r "$W/cached-cache" "$W/index-cache"
cp "$W/cached/$OUT/B.trace" "$W/cached-B.trace"
# whether the outputs hold the compile's part of the key, so that a plain module's `.usage` stays with the service
part=$("$PYTHON" "$RECORD_CHECK" key-part "$W/cached.requests")
if [ "$part" = yes ]; then plain='eager=0 fetched=0'; else plain='eager=1 fetched=0'; fi
# whether the service record names the compile's compact usage record (`usage.compact`, from `lean --usage-compact`),
# which the usage index then names by the service's digest (cases e, f, g); without one, the index holds the compact
# record Lake made of the `.usage` it took
compact=$("$PYTHON" -c 'import json, sys
print("yes" if "usage.compact" in json.load(open(sys.argv[1]))["remote"]["outputs"] else "no")' "$W/cached-B.trace")
echo "the service declares usage.compact: $compact"

if want a; then
  test_cmd_eq "M usage $plain
M resolved eager=0 fetched=0
T.A usage $plain
T.A resolved eager=0 fetched=0
T.B usage $plain
T.B resolved eager=0 fetched=0
T.C usage $plain
T.C resolved eager=0 fetched=0" fetches cached "$W/cached"
  if [ "$part" = yes ]; then
    # nor any importer view, which only a decision reads
    test_cmd_eq "M usekey.views eager=0 fetched=0
T.A usekey.views eager=0 fetched=0
T.B usekey.views eager=0 fetched=0
T.C usekey.views eager=0 fetched=0" "$PYTHON" "$RECORD_CHECK" fetches --ext=usekey.views "$W/cached.requests" \
      "$W/cached" "${mods[@]}"
    test_cmd_eq 'views files=0 bytes=0' "$PYTHON" "$RECORD_CHECK" view-bytes "$W/cached.requests" "$W/cached" \
      "${mods[@]}"
  fi
  if [ "$compact" = yes ]; then
    # nor any compact usage record, which only the usage index's pre-filter reads
    test_cmd_eq "T.A usage.compact eager=0 fetched=0
T.B usage.compact eager=0 fetched=0
T.C usage.compact eager=0 fetched=0" compact_fetches cached "$W/cached" T.A T.B T.C
  fi
  for mod in "${mods[@]}"; do
    if [ "$mod" = M ]; then stem="$W/cached/.lake/build/lib/lean/M"; else stem="$W/cached/$OUT/${mod#T.}"; fi
    usepack_alone "$stem"
    test_cmd usepack_has "$stem.usepack" k
    exts='usage resolved'
    [ "$part" = yes ] && exts="$exts usekey.views"
    for ext in $exts; do
      digest=$(recorded "$stem" "$ext")
      case $ext in usage) tag=u ;; usekey.views) tag=w ;; *) tag=v ;; esac
      if [ "$ext" != usage ] || [ "$plain" = 'eager=0 fetched=0' ]; then
        test_cmd_eq "$digest" usepack_ref "$stem.usepack" "$tag"
      else
        test_cmd_fails usepack_ref "$stem.usepack" "$tag"
        FAKE_CAS= usepack_part "$stem.usepack" "$tag" > "$W/part.tmp"
        test_exp "$digest" = "$(sha256sum < "$W/part.tmp" | cut -c1-64)/$(( $(wc -c < "$W/part.tmp") ))"
      fi
    done
  done
fi

if want b; then
  unused_edit "$W/cached"
  LAKE_CACHE_DIR="$W/cached-cache" remote_build cached-edit "$W/cached" -v "${targets[@]}"
  test_cmd_eq 'executed T.A' remote_results cached-edit executed
  test_cmd_eq 'kept T.B' remote_results cached-edit kept
  fetches cached-edit "$W/cached" > "$W/cached-edit.fetches"
  cat "$W/cached-edit.fetches"
  match_pat '^T\.B resolved eager=0 fetched=[1-9][0-9]*$' "$W/cached-edit.fetches"
  # T.B's decision reads its `.usage`, fetched when it stayed with the service
  if [ "$part" = yes ]; then
    match_pat '^T\.B usage eager=0 fetched=[1-9][0-9]*$' "$W/cached-edit.fetches"
  else
    match_pat '^T\.B usage eager=0 fetched=0$' "$W/cached-edit.fetches"
  fi
  match_pat '^T\.C usage eager=0 fetched=0$' "$W/cached-edit.fetches"
  match_pat '^T\.C resolved eager=0 fetched=0$' "$W/cached-edit.fetches"
  if [ "$part" = yes ]; then
    # T.A's views came with its outputs, and they are all the build took of views: T.B's decision reads them
    test_cmd_eq "T.A usekey.views eager=1 fetched=0
T.B usekey.views eager=0 fetched=0" "$PYTHON" "$RECORD_CHECK" fetches --ext=usekey.views "$W/cached-edit.requests" \
      "$W/cached" T.A T.B
    views=$(recorded "$W/cached/$OUT/A" usekey.views)
    test_cmd_eq "views files=1 bytes=${views#*/}" "$PYTHON" "$RECORD_CHECK" view-bytes "$W/cached-edit.requests" \
      "$W/cached" "${mods[@]}"
  fi
fi

if want c; then
  # The service lost T.B's `.resolved`
  (
    export FAKE_CAS="$W/lost-cas" LAKE_CACHE_DIR="$W/lost-cache"
    cp -r "$W/cas" "$FAKE_CAS"
    make_lazy "$W/lost"
    remote_build lost-cached "$W/lost" "${targets[@]}"
    digest=$(recorded "$W/lost/$OUT/B" resolved)
    test_cmd rm -- "$FAKE_CAS/${digest%%/*}"
    unused_edit "$W/lost"
    remote_build lost "$W/lost" -v "${targets[@]}"
    compiled lost T.A T.B
    assert_no_keep lost
    match_text 'B.resolved: not fetched from the build service' "$W/lost.out"
  )
  # The service is down, and the fallback builds here
  (
    export FAKE_CAS="$W/down-cas" LAKE_CACHE_DIR="$W/down-cache" LAKE_REMOTE_EXEC_FALLBACK=local FAKE_DOWN_FILE="$W/down"
    cp -r "$W/cas" "$FAKE_CAS"
    make_lazy "$W/down-tree"
    remote_build down-cached "$W/down-tree" "${targets[@]}"
    unused_edit "$W/down-tree"
    touch "$W/down"
    remote_build down "$W/down-tree" -v "${targets[@]}"
    test_cmd_eq $'local T.A\nlocal T.B' remote_results down local
    assert_no_keep down
    # the decision reads the `.usage` first when it stayed with the service (the key part), else the `.resolved`
    match_pat 'B\.(usage|resolved): not fetched from the build service' "$W/down.out"
  )
  # No service at all: a local build of a tree the service built
  (
    export FAKE_CAS="$W/none-cas" LAKE_CACHE_DIR="$W/none-cache"
    cp -r "$W/cas" "$FAKE_CAS"
    make_lazy "$W/none"
    remote_build none-cached "$W/none" "${targets[@]}"
    unused_edit "$W/none"
    build_at none "$W/none" -v "${targets[@]}"
    match_text 'Built T.B' "$W/none.out"
    no_match_text 'Replayed T.B' "$W/none.out"
    match_pat 'B\.(usage|resolved): not fetched from the build service \(this build uses no build service\)' \
      "$W/none.out"
  )
fi

if want d; then
  # Restored from the Lake cache of `cached`, as the all-cached build left it
  make_lazy "$W/restored"
  LAKE_CACHE_DIR="$W/restored-cache" remote_build restored "$W/restored" "${targets[@]}"
  test_cmd_eq $'local-cache M\nlocal-cache T.A\nlocal-cache T.B\nlocal-cache T.C' remote_results restored
  test_cmd_eq "$(recorded "$W/restored/$OUT/B" resolved)" usepack_ref "$W/restored/$OUT/B.usepack" v
  unused_edit "$W/restored"
  LAKE_CACHE_DIR="$W/restored-cache" remote_build restored-edit "$W/restored" -v "${targets[@]}"
  compiled restored-edit T.A
  test_cmd_eq 'kept T.B' remote_results restored-edit kept
  fetches restored-edit "$W/restored" > "$W/restored-edit.fetches"
  cat "$W/restored-edit.fetches"
  match_pat '^T\.B resolved eager=0 fetched=[1-9][0-9]*$' "$W/restored-edit.fetches"
  # A pack of format 1 (the usage index is off, so that it cannot restore T.B's earlier compile instead)
  (
    export LAKE_ARTIFACT_CACHE=false LAKE_CACHE_DIR="$W/old-cache"
    make_lazy "$W/old"
    remote_build old-cached "$W/old" "${targets[@]}"
    pack="$W/old/$OUT/B.usepack"
    sed '1s/^lake-usepack 3 /lake-usepack 1 /' "$pack" > "$pack.tmp"
    test_cmd mv -f "$pack.tmp" "$pack"
    test_cmd_out 'lake-usepack 1 ' head -n 1 "$pack"
    unused_edit "$W/old"
    remote_build old "$W/old" -v "${targets[@]}"
    compiled old T.A T.B
    assert_no_keep old
    match_text 'B.usepack: not a usage-cutoff pack this Lake can read' "$W/old.out"
  )
fi

if want e; then
  lh=$("$PYTHON" -c 'import json, sys; print(json.load(open(sys.argv[1]))["localHash"])' "$W/cached-B.trace")
  pres=("$W/index-cache/usage-index/cutoff/$lh/"*.pre)
  test_exp "${#pres[@]}" = 1
  test_exp -f "${pres[0]}"
  if [ "$compact" = yes ]; then
    test_exp "$(cat "${pres[0]}")" = "lake-compact-ref 1 $(recorded "$W/cached-B" usage.compact)"
  else
    # the compact record Lake made of the `.usage` it took, held in the index
    test_cmd_out 'LKUP' head -c 4 "${pres[0]}"
  fi
fi

if want f; then
  cp -r "$W/index-cache" "$W/index-f-cache"
  make_lazy "$W/index-f"
  unused_edit "$W/index-f"
  LAKE_CACHE_DIR="$W/index-f-cache" remote_build index-f "$W/index-f" -v "${targets[@]}"
  match_text 'usage index: restored' "$W/index-f.out"
  test_cmd_eq 'kept T.B' remote_results index-f kept
  if [ "$compact" = yes ]; then
    compact_fetches index-f "$W/index-f" T.B > "$W/index-f.fetches"
    cat "$W/index-f.fetches"
    match_pat '^T\.B usage\.compact eager=0 fetched=[1-9][0-9]*$' "$W/index-f.fetches"
  fi
fi

if want g && [ "$compact" != yes ]; then
  echo "g: not run: the service declares no usage.compact, so no index entry names a compact record by digest"
elif want g; then
  (
    export FAKE_CAS="$W/nocompact-cas"
    cp -r "$W/cas" "$FAKE_CAS"
    cp -r "$W/index-cache" "$W/nocompact-cache"
    digest=$(recorded "$W/cached-B" usage.compact)
    test_cmd rm -- "$FAKE_CAS/${digest%%/*}"
    make_lazy "$W/nocompact"
    unused_edit "$W/nocompact"
    LAKE_CACHE_DIR="$W/nocompact-cache" remote_build nocompact "$W/nocompact" -v "${targets[@]}"
    no_match_text 'usage index: restored' "$W/nocompact.out"
    match_pat '\.pre: not fetched from the build service' "$W/nocompact.out"
    compiled nocompact T.B
    assert_no_keep nocompact
  )
fi

if want h; then
  (
    export FAKE_CAS="$W/recover-cas" LAKE_CACHE_DIR="$W/recover-cache"
    cp -r "$W/cas" "$FAKE_CAS"
    make_lazy "$W/recover"
    remote_build recover-cached "$W/recover" "${targets[@]}"
    unused_edit "$W/recover"
    LAKE_REMOTE_EXEC_FALLBACK=local FAKE_UNREACHABLE=1 remote_build recover-outage "$W/recover" -v "${targets[@]}"
    test_cmd_eq $'local T.A\nlocal T.B' remote_results recover-outage local
    assert_no_keep recover-outage
    match_pat 'B\.(usage|resolved): not fetched from the build service' "$W/recover-outage.out"
    # the service is back: nothing compiles here (A and B, which the fallback built, go to the service or come from the
    # Lake cache)
    remote_build recover-back "$W/recover" "${targets[@]}"
    test_cmd_eq '' remote_results recover-back local
    printf '\ndef unusedAgain : Nat := 0\n' >> "$W/recover/T/A.lean"
    remote_build recover-keep "$W/recover" -v "${targets[@]}"
    test_cmd_eq 'kept T.B' remote_results recover-keep kept
    test_cmd_eq '' remote_results recover-keep local
  )
fi
rm -f produced.out
