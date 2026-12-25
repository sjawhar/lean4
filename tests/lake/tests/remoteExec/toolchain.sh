# The toolchains remoteExec's cases run (`source`d by remoteExec/test.sh and by sharedToolchainStamps/test.sh).
#
# toolchain DIR: DIR becomes a toolchain that holds the test's Lake beside Lean, as a release does: the files of
# `lean --print-prefix`, with a copy of $LAKE as `bin/lake`. Lean loads Lake's own shared library as a plugin wherever
# it loads a plugin of the workspace, and a request names that library only under the sysroot: the test's Lake has it
# in tests/lake/.lake/build, so it sends no request that loads a plugin (`plugin … has no path in the action's input
# root`). Beside Lean, Lake's library is the sysroot's lib/lean/libLake_shared.so. `bin/lake` is a copy, never a hard
# link: a link moves the status-change time of the shared toolchain's `bin/lake`, which the admission of every other
# build compares (`compiler-digest.verified`), so every build that runs beside it would compile with
# `toolchain-unverified`. `lib/lean` holds copies of the sysroot's entries, for the same reason not hard links, and not
# symbolic links either: the decision refuses a toolchain module whose record or import file resolves outside the
# admitted toolchain (`Lake.Usage.checkClosure`), while a copy at another path is admitted. It leaves out the shared
# `lib/lean/compiler-digest.verified`, which records the stamp of the shared `bin/lake`, not of the copy: so Lake
# verifies DIR once and writes DIR's own `.verified` (`Lean.Toolchain.admitVerifying`) and admits DIR. The other
# entries of DIR are symbolic links, which change nothing of what they name.
toolchain() {
  local sysroot f
  sysroot=$(lean --print-prefix)
  rm -rf "$1"; mkdir -p "$1/bin" "$1/lib/lean"
  for f in "$sysroot"/*; do case ${f##*/} in bin|lib) ;; *) ln -s "$f" "$1/" ;; esac; done
  for f in "$sysroot"/bin/*; do [ "${f##*/}" = lake ] || ln -s "$f" "$1/bin/"; done
  for f in "$sysroot"/lib/*; do [ "${f##*/}" = lean ] || ln -s "$f" "$1/lib/"; done
  copy_lean_lib "$1" "$sysroot/lib/lean"
  f=$(command -v "$LAKE")
  cp "$f" "$1/bin/lake"
}
# copy_lean_lib DIR SRC: copies each entry of SRC that is not there yet into DIR/lib/lean, with every symbolic link in
# it resolved, but the toolchain's `.verified` file, which DIR gets of its own
copy_lean_lib() {
  local f
  for f in "$2"/*; do
    case ${f##*/} in compiler-digest.verified) continue ;; esac
    [ -e "$1/lib/lean/${f##*/}" ] || cp -RL --preserve=mode,timestamps "$f" "$1/lib/lean/"
  done
}
# The `.olean` files of the test's Lake (beside it), which `own_toolchain` puts in a toolchain
OWN_LAKE_LIB=$(dirname "$(command -v "$LAKE")")/../lib/lean
# own_toolchain DIR: `toolchain DIR`, with each entry of the test's Lake's lib/lean (its `.olean` files) copied over the
# sysroot's entry of that name in DIR/lib/lean, as a release has those of its `bin/lake`: a `lakefile.lean`, which
# imports Lake, needs them. The sysroot's other files stay, Lake's shared library among them
own_toolchain() {
  local f
  toolchain "$1"
  for f in "$OWN_LAKE_LIB"/*; do
    case ${f##*/} in compiler-digest.verified) continue ;; esac
    rm -rf "$1/lib/lean/${f##*/}"
    cp -RL --preserve=mode,timestamps "$f" "$1/lib/lean/"
  done
}
