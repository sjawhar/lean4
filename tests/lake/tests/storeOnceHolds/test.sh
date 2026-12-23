#!/usr/bin/env bash
source ../common.sh
set +e

# LINUX-3839: times no-change builds of packages of many modules over deep import closures (see `lakefile.lean`).
# `STORE_ONCE_HOLDS_SHAPES` lists the packages as `LxWxF` (layers, modules per layer, imports per module);
# `STORE_ONCE_HOLDS_MODES` the timed commands (`build`: `lake build`, `nobuild`: `lake build --no-build`), whose runs
# alternate; `STORE_ONCE_HOLDS_RUNS` the timed runs of each; `STORE_ONCE_HOLDS_TIMEOUT` the seconds a timed build may
# take. `STORE_ONCE_HOLDS_COMPILE_TIMEOUT` and `STORE_ONCE_HOLDS_COMPILE_THREADS` bound the untimed build that compiles
# a package: its seconds and its `lean` processes at once. Prints each time and the median of each mode, and fails
# when a build fails.
shapes=${STORE_ONCE_HOLDS_SHAPES:-15x100x4}
modes=${STORE_ONCE_HOLDS_MODES:-build nobuild}
runs=${STORE_ONCE_HOLDS_RUNS:-5}
timeout_s=${STORE_ONCE_HOLDS_TIMEOUT:-300}
compile_timeout_s=${STORE_ONCE_HOLDS_COMPILE_TIMEOUT:-1800}
compile_threads=${STORE_ONCE_HOLDS_COMPILE_THREADS:-4}

./clean.sh
# Without `LEAN_NUM_THREADS`, Lake's task pool and its build slots take one thread per online processor.
echo "holds node nproc=$(nproc) online=$(getconf _NPROCESSORS_ONLN)" \
  "cpu=$(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ *//')"

# Writes the package of `$2` layers of `$3` modules, each importing `$4` modules of the layer below, into `$1`.
generate() {
  local dir=$1 layers=$2 width=$3 fanin=$4 l i j
  mkdir -p "$dir/H"
  cp lakefile.lean "$dir/"
  for ((l = 0; l < layers; l++)); do
    mkdir -p "$dir/H/L$l"
    for ((i = 0; i < width; i++)); do
      {
        if ((l > 0)); then
          for ((j = 0; j < fanin; j++)); do echo "import H.L$((l - 1)).M$(((i + j) % width))"; done
        fi
        echo "def l${l}m$i : Nat := $l"
      } > "$dir/H/L$l/M$i.lean"
    done
  done
  for ((i = 0; i < width; i++)); do echo "import H.L$((layers - 1)).M$i"; done > "$dir/H.lean"
}

# Runs `lake build` (with `--no-build` in mode `nobuild`) in `$1` for at most `$4` seconds, its output in `$3`. Sets
# `rc`, and `ms`, `user_ms` and `sys_ms`, the wall, user and system time of the build.
build() {
  local dir=$1 mode=$2 out=$PWD/$3 limit=$4 real user sys
  local -a args=(build)
  [ "$mode" = nobuild ] && args+=(--no-build)
  local TIMEFORMAT='%3R %3U %3S'
  { time (cd "$dir" && timeout "$limit" "$LAKE" "${args[@]}" > "$out" 2>&1); } 2> produced.time
  rc=$?
  read -r real user sys < produced.time
  ms=$(awk -v s="$real" 'BEGIN { printf "%d", s * 1000 }')
  user_ms=$(awk -v s="$user" 'BEGIN { printf "%d", s * 1000 }')
  sys_ms=$(awk -v s="$sys" 'BEGIN { printf "%d", s * 1000 }')
}

median() {
  printf '%s\n' "$@" | sort -n | awk '{ a[NR] = $1 }
    END { if (NR % 2) print a[(NR + 1) / 2]; else printf "%d\n", (a[NR / 2] + a[NR / 2 + 1]) / 2 }'
}

failed=0
for shape in $shapes; do
  if ! [[ $shape =~ ^([1-9][0-9]*)x([1-9][0-9]*)x([1-9][0-9]*)$ ]] ||
      ((BASH_REMATCH[3] > BASH_REMATCH[2])); then
    echo "holds shape=$shape: not LxWxF with 1 <= F <= W"
    failed=1
    continue
  fi
  layers=${BASH_REMATCH[1]} width=${BASH_REMATCH[2]} fanin=${BASH_REMATCH[3]}
  modules=$((layers * width + 1))
  dir=work/$shape
  # One package at a time: a deep package's setup files take much of the test's disk.
  rm -rf work
  generate "$dir" "$layers" "$width" "$fanin"
  # Untimed: the build that compiles every module, then one no-change build, so that the timed builds find every
  # file that a build writes already written. The compile runs fewer `lean` processes at once than there are
  # processors, as the memory limit of a small Job counts the page cache that it dirties.
  for step in compile warm; do
    if [ "$step" = compile ]; then
      LEAN_NUM_THREADS=$compile_threads build "$dir" build "produced.$shape.$step.log" "$compile_timeout_s"
    else
      build "$dir" build "produced.$shape.$step.log" "$timeout_s"
    fi
    echo "holds shape=$shape modules=$modules $step ms=$ms rc=$rc"
    tail -n 3 "produced.$shape.$step.log" | sed 's/^/  /'
    [ "$rc" = 0 ] || break
  done
  if [ "$rc" != 0 ]; then
    tail -n 30 "produced.$shape.$step.log"
    failed=1
    continue
  fi
  # The compile's writes go to disk before the timed builds, not during them.
  sync
  declare -A times=() stopped=()
  for mode in $modes; do times[$mode]="" stopped[$mode]=""; done
  for ((run = 1; run <= runs; run++)); do
    for mode in $modes; do
      [ -z "${stopped[$mode]}" ] || continue
      log=produced.$shape.$mode.$run.log
      build "$dir" "$mode" "$log" "$timeout_s"
      echo "holds shape=$shape modules=$modules mode=$mode run=$run ms=$ms user_ms=$user_ms sys_ms=$sys_ms rc=$rc"
      tail -n 40 "$log" | sed 's/^/  /'
      if [ "$rc" = 0 ]; then
        times[$mode]="${times[$mode]} $ms"
      else
        stopped[$mode]=1
        failed=1
      fi
    done
  done
  for mode in $modes; do
    read -ra ok <<< "${times[$mode]}"
    if [ "${#ok[@]}" = 0 ]; then
      echo "holds shape=$shape modules=$modules mode=$mode median_ms=none runs_ms=none"
    else
      echo "holds shape=$shape modules=$modules mode=$mode median_ms=$(median "${ok[@]}") runs_ms=$(IFS=,; echo "${ok[*]}")"
    fi
  done
done
exit "$failed"
