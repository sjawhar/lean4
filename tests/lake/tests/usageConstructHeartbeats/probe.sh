# Sourced by test.sh and driver.sh, with `work` a scratch directory.
#
# `probe LEAN LABEL MODE [VAR=VALUE...]` elaborates `probe.lean` under LEAN, with usage recording on (`--usage`) when MODE
# is `on` and off when it is `off`, in an environment with the given variables, and writes the heartbeats of each of its
# five commands to $work/LABEL.txt, its control's to $work/LABEL.control and its whole output to $work/LABEL.out. It
# sets `why` and returns 1 unless the probe printed five counts, not all equal (the control that the instrument sees the
# work of each command), and one control count.
probe() {
  local lean=$1 label=$2 mode=$3; shift 3
  cp probe.lean "$work/Probe.lean"
  local usage=()
  [ "$mode" = on ] && usage=(--usage="Probe-$label.usage")
  (cd "$work" && env "$@" "$lean" --root=. -o "Probe-$label.olean" "${usage[@]}" Probe.lean) > "$work/$label.out" 2>&1
  grep -oE 'heartbeats [0-9]+' "$work/$label.out" | sed 's/^heartbeats //' > "$work/$label.txt"
  grep -oE 'control [0-9]+' "$work/$label.out" | sed 's/^control //' > "$work/$label.control"
  echo "$label ($mode): $(tr '\n' ' ' < "$work/$label.txt")control $(cat "$work/$label.control")"
  if [ "$(wc -l < "$work/$label.txt")" -ne 5 ] || [ "$(wc -l < "$work/$label.control")" -ne 1 ]; then
    why="the probe under $lean printed $(wc -l < "$work/$label.txt") counts and $(wc -l < "$work/$label.control") \
control counts, not 5 and 1"; cat "$work/$label.out"; return 1
  fi
  if [ "$(sort -u "$work/$label.txt" | wc -l)" -lt 2 ]; then
    why="every command under $lean counted the same"; return 1
  fi
}

# `gate LEAN [VAR=VALUE...]`: the heartbeat rule of usage recording (R5, LINUX-4034): each of the five commands counts
# the same heartbeats with recording on and off under LEAN, so that no recorder allocates or frees a counted object
# inside the compile. The instrument's control: the probe's control allocates one counted object in the recording-on
# run alone (`HB_PROBE_CONTROL`), and the comparison must see exactly +1 there, else it is UNKNOWN. Prints
# `CASE heartbeat_parity: PASS|FAIL|UNKNOWN (...)` and returns 0 on PASS, 1 otherwise.
gate() {
  local lean=$1; shift
  probe "$lean" on on HB_PROBE_CONTROL=1 "$@" || { echo "CASE heartbeat_parity: UNKNOWN ($why)"; return 1; }
  probe "$lean" off off "$@" || { echo "CASE heartbeat_parity: UNKNOWN ($why)"; return 1; }
  local c=$(( $(cat "$work/on.control") - $(cat "$work/off.control") ))
  if [ "$c" -ne 1 ]; then
    echo "CASE heartbeat_parity: UNKNOWN (the control counted $c on against off, not exactly 1: the comparison does \
not see one allocation)"; return 1
  fi
  if cmp -s "$work/on.txt" "$work/off.txt"; then
    echo "CASE heartbeat_parity: PASS (recording on = off on 5 commands; control +1)"
  else
    echo "CASE heartbeat_parity: FAIL (recording on and off differ: a recorder counts heartbeats inside the compile)"
    diff "$work/off.txt" "$work/on.txt"; return 1
  fi
}
