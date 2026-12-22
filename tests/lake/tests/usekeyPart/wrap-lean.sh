#!/usr/bin/env bash
# wrap-lean.sh link SYSROOT DEST PARTS: makes DEST a toolchain of links to SYSROOT whose bin/lean is a wrapper
# wrap-lean.sh inplace SYSROOT PARTS: replaces SYSROOT/bin/lean by the wrapper (the real one becomes bin/lean.real)
# wrap-lean.sh undo SYSROOT: puts SYSROOT/bin/lean.real back
#
# The wrapper runs the real `lean` with the arguments it was given. When they hold `--usage=FILE` and the real `lean`
# knows `--usekey`, the run's part goes to `PARTS/<n>.part`, if the real `lean` knows `--usage-compact` its compact
# record to `PARTS/<n>.compact`, and if it knows `--usekey-views` its importer views to `PARTS/<n>.views`, with the
# working directory and the arguments in `PARTS/<n>.args`, `<n>` a name of its own per run (check.py reads them). An
# option the arguments lack, the wrapper adds right after `--usage` (`--usekey=PARTS/<n>.part`,
# `--usage-compact=PARTS/<n>.compact`, `--usekey-views=PARTS/<n>.views`); a file an option names already (a Lake that
# passes it itself), it copies there once the real `lean` exits, before Lake reads it. It uses no environment
# variable and only shell builtins and `cp` by its path: a service action runs it with the action's environment alone.
set -euo pipefail
mode=$1

write_wrapper() {   # write_wrapper REAL PARTS OUT
  local real=$1 parts=$2 out=$3 knows=0 compact=0 views=0 help cpbin
  help=$("$real" --help 2>&1 || true)
  case $help in *--usekey*) knows=1 ;; esac
  case $help in *--usage-compact*) compact=1 ;; esac
  case $help in *--usekey-views*) views=1 ;; esac
  cpbin=$(command -v cp)
  mkdir -p "$parts"
  cat > "$out" <<EOF
#!/bin/bash
real='$real'
parts='$parts'
if [ $knows = 1 ]; then
  usage='' key='' comp='' vw=''
  for a in "\$@"; do
    case \$a in
      --usage=*) usage=1 ;;
      --usekey=*) key=\${a#--usekey=} ;;
      --usage-compact=*) comp=\${a#--usage-compact=} ;;
      --usekey-views=*) vw=\${a#--usekey-views=} ;;
    esac
  done
  if [ -n "\$usage" ]; then
    n="\${EPOCHREALTIME/./}-\$\$-\$RANDOM"
    args=()
    for b in "\$@"; do
      args+=("\$b")
      case \$b in --usage=*)
        [ -n "\$key" ] || args+=("--usekey=\$parts/\$n.part")
        [ $compact = 0 ] || [ -n "\$comp" ] || args+=("--usage-compact=\$parts/\$n.compact")
        [ $views = 0 ] || [ -n "\$vw" ] || args+=("--usekey-views=\$parts/\$n.views")
        ;;
      esac
    done
    printf '%s\n' "\$PWD" "\${args[@]}" > "\$parts/\$n.args"
    if [ -z "\$key" ] && [ -z "\$comp" ] && [ -z "\$vw" ]; then exec "\$real" "\${args[@]}"; fi
    rc=0
    "\$real" "\${args[@]}" || rc=\$?
    if [ -n "\$key" ] && [ -f "\$key" ]; then '$cpbin' "\$key" "\$parts/\$n.part"; fi
    if [ -n "\$comp" ] && [ -f "\$comp" ]; then '$cpbin' "\$comp" "\$parts/\$n.compact"; fi
    if [ -n "\$vw" ] && [ -f "\$vw" ]; then '$cpbin' "\$vw" "\$parts/\$n.views"; fi
    exit \$rc
  fi
fi
exec "\$real" "\$@"
EOF
  chmod +x "$out"
  echo "wrap-lean.sh: $out wraps $real (adds --usekey: $knows, --usage-compact: $compact," \
    "--usekey-views: $views), parts in $parts"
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
