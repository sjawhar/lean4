#!/usr/bin/env bash
# wrap-lean.sh link SYSROOT DEST PARTS: makes DEST a toolchain of links to SYSROOT whose bin/lean is a wrapper
# wrap-lean.sh inplace SYSROOT PARTS: replaces SYSROOT/bin/lean by the wrapper (the real one becomes bin/lean.real)
# wrap-lean.sh undo SYSROOT: puts SYSROOT/bin/lean.real back
#
# The wrapper runs the real `lean` with the arguments it was given. When they hold `--usage=FILE` and the real `lean`
# knows `--usekey`, it adds `--usekey=PARTS/<n>.part` right after that argument and writes the working directory and the
# arguments to `PARTS/<n>.args`, `<n>` a name of its own per run (check.py reads both). It uses no environment
# variable and only shell builtins: a service action runs it with the action's environment alone.
set -euo pipefail
mode=$1

write_wrapper() {   # write_wrapper REAL PARTS OUT
  local real=$1 parts=$2 out=$3 knows=0 help
  help=$("$real" --help 2>&1 || true)
  case $help in *--usekey*) knows=1 ;; esac
  mkdir -p "$parts"
  cat > "$out" <<EOF
#!/bin/bash
real='$real'
parts='$parts'
if [ $knows = 1 ]; then
  for a in "\$@"; do
    case \$a in --usage=*)
      n="\${EPOCHREALTIME/./}-\$\$-\$RANDOM"
      args=()
      for b in "\$@"; do
        args+=("\$b")
        case \$b in --usage=*) args+=("--usekey=\$parts/\$n.part") ;; esac
      done
      printf '%s\n' "\$PWD" "\${args[@]}" > "\$parts/\$n.args"
      exec "\$real" "\${args[@]}"
      ;;
    esac
  done
fi
exec "\$real" "\$@"
EOF
  chmod +x "$out"
  echo "wrap-lean.sh: $out wraps $real (adds --usekey: $knows), parts in $parts"
}

case $mode in
  link)
    src=$(cd "$2" && pwd) dest=$3 parts=$4
    mkdir -p "$dest/bin"
    for e in "$src"/*; do
      [ "$(basename "$e")" = bin ] || ln -sfn "$e" "$dest/$(basename "$e")"
    done
    for e in "$src"/bin/*; do
      [ "$(basename "$e")" = lean ] || ln -sfn "$e" "$dest/bin/$(basename "$e")"
    done
    write_wrapper "$src/bin/lean" "$parts" "$dest/bin/lean"
    ;;
  inplace)
    src=$(cd "$2" && pwd) parts=$3
    test ! -e "$src/bin/lean.real"
    mv "$src/bin/lean" "$src/bin/lean.real"
    write_wrapper "$src/bin/lean.real" "$parts" "$src/bin/lean"
    ;;
  undo)
    src=$(cd "$2" && pwd)
    test -e "$src/bin/lean.real"
    mv -f "$src/bin/lean.real" "$src/bin/lean"
    ;;
  *) echo "wrap-lean.sh: unknown mode $mode" >&2; exit 2 ;;
esac
