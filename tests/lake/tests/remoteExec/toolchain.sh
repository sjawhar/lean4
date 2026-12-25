# The toolchains remoteExec's cases run (`source`d by remoteExec/test.sh and by sharedToolchainStamps/test.sh).
#
# A copy gives Lake its own installation path and leaves the shared
# executable and its verification stamp intact.
toolchain() {
  local sysroot f
  sysroot=$(lean --print-prefix)
  rm -rf "$1"; mkdir -p "$1/bin" "$1/lib/lean"
  for f in "$sysroot"/*; do case ${f##*/} in bin|lib) ;; *) ln -s "$f" "$1/" ;; esac; done
  for f in "$sysroot"/bin/*; do [ "${f##*/}" = lake ] || ln -s "$f" "$1/bin/"; done
  for f in "$sysroot"/lib/*; do [ "${f##*/}" = lean ] || ln -s "$f" "$1/lib/"; done
  link_lean_lib "$1" "$sysroot/lib/lean"
  f=$(command -v "$LAKE")
  cp "$f" "$1/bin/lake"
}
# link_lean_lib DIR SRC: links each entry of SRC into DIR/lib/lean that is not there yet, but the toolchain's
# `.verified` file, which DIR gets of its own
link_lean_lib() {
  local f
  for f in "$2"/*; do
    case ${f##*/} in compiler-digest.verified) continue ;; esac
    [ -e "$1/lib/lean/${f##*/}" ] || ln -s "$f" "$1/lib/lean/"
  done
}
# The `.olean` files of the test's Lake (beside it), which `own_toolchain` puts in a toolchain
OWN_LAKE_LIB=$(dirname "$(command -v "$LAKE")")/../lib/lean
# own_toolchain DIR: `toolchain DIR`, with the `.olean` files of the test's Lake in DIR/lib/lean in place of the
# sysroot's, as a release has those of its `bin/lake`: a `lakefile.lean`, which imports Lake, needs them. The sysroot's
# other files stay, Lake's shared library among them
own_toolchain() {
  local sysroot
  sysroot=$(lean --print-prefix)
  toolchain "$1"
  rm -rf "$1/lib/lean"; mkdir -p "$1/lib/lean"
  link_lean_lib "$1" "$OWN_LAKE_LIB"
  link_lean_lib "$1" "$sysroot/lib/lean"
}
