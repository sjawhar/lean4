#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
# A service action whose part of the usage key (`usekey.part`, `doc/dev/usekey-part.md`) lies about one field
# (`FAKE_PLANT_USEKEY`). Lake makes the key from the part (`Module.acceptUsekey`): each lie gives no key, or a key that
# the module's own check refuses, so after an edit that sends the module to its check it compiles again. The control,
# the same builds with the true part, keeps it.
export LAKE_USAGE_CUTOFF_TRACE=1

# make_plant_tree DIR -- `T.X` imports `T.A` (a direct import with a closure) and `T.PM`, a `module` file whose macro
# it uses (an `extra` module of its `.usage`, and a module-system file of its closure)
make_plant_tree() {
  make_pkg "$1"
  write_a "$1"
  printf 'module\npublic section\nsyntax "mkv" : term\nmacro_rules | `(mkv) => `(1)\nend\n' > "$1/T/PM.lean"
  printf 'import T.PM\nimport T.A\n/-! A user of a macro of a module file. -/\ntheorem x : (mkv : Nat) = a := rfl\n' \
    > "$1/T/X.lean"
}

# field EXPECT REASON: EXPECT is `keep` (the control), `none` (no key, with REASON) or `stale` (a key the module's own
# check refuses)
check_plant() {
  local field=$1 expect=$2 reason=${3:-} tree="$W/$1"
  export FAKE_CAS="$W/cas-$1"
  make_plant_tree "$tree"
  if [ "$field" = control ]; then
    remote_build "$field-1" "$tree" -v T.X
  else
    FAKE_PLANT_USEKEY="T.X:$field" remote_build "$field-1" "$tree" -v T.X
  fi
  case "$expect" in
    none) match_text "usage cutoff: key T.X: none: $reason" "$W/$field-1.out" ;;
    *) no_match_text "usage cutoff: key T.X: none:" "$W/$field-1.out" ;;
  esac
  unused_edit "$tree"
  remote_build "$field-2" "$tree" -v T.X
  case "$expect" in
    keep) match_text "Replayed T.X" "$W/$field-2.out" ;;
    *) no_match_text "Replayed T.X" "$W/$field-2.out"
       match_text "usage cutoff: decision T.X: compile" "$W/$field-2.out" ;;
  esac
}

check_plant control keep
check_plant refused none "a workspace module of its closure had no digests when it compiled"
check_plant importedClosures none "a direct import's closure is not the one it compiled against"
check_plant extra-digest none "T.PM, a module it used beyond its closure, changed while it compiled"
check_plant extra-olean none "T.PM, a module it used beyond its closure, is not the .olean its compile read"
check_plant olean stale
check_plant modsys stale
