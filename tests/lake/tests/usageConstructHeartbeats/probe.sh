# Sourced by test.sh and driver.sh, with `work` a scratch directory. `probe LEAN LABEL` elaborates `probe.lean` under
# LEAN with usage recording on (`--usage`), so that the construct markers run, and writes the heartbeats of each of its
# five commands to $work/LABEL.txt and its whole output to $work/LABEL.out. It sets `why` and returns 1 unless the probe
# printed five counts and not all equal: the control that the instrument sees the work of each command.
probe() {
  cp probe.lean "$work/Probe.lean"
  (cd "$work" && "$1" --root=. -o "Probe-$2.olean" --usage="Probe-$2.usage" Probe.lean) > "$work/$2.out" 2>&1
  grep -oE 'heartbeats [0-9]+' "$work/$2.out" > "$work/$2.txt"
  echo "$2:"; cat "$work/$2.txt"
  if [ "$(wc -l < "$work/$2.txt")" -ne 5 ]; then
    why="the probe under $1 printed $(wc -l < "$work/$2.txt") counts, not 5"; cat "$work/$2.out"; return 1
  fi
  if [ "$(sort -u "$work/$2.txt" | wc -l)" -lt 2 ]; then
    why="every command under $1 counted the same"; return 1
  fi
}
