# Helpers that compare two captured Lake builds (LINUX-3136). A run directory holds `rc` (the
# exit code), `log` (stdout and stderr) and `build/` (a copy of the workspace's `.lake/build`).

PYTHON="${PYTHON:-python3}"

# Files under `.lake/build/` whose bytes are not compared; they stay in the path inventory.
# `outputs.stamps` records each output's device, inode, size and modification time
# (`Module.outputsStampFile`, `Lake/Config/Module.lean:165-171`), which differ for every new file.
FORGET_STORE_BYTE_EXCLUSIONS=(outputs.stamps)

# _forget_store_log MODE LOG [ARG...]: the log operations, on bytes; `modules-all LOG DIR VERB...`
# writes to each DIR/VERB.modules what `built_modules LOG VERB` prints. A job line is the line that
# `Monitor.reportJob` prints: `<icon> [<n>/<m>][ (Optional)] <verb> <caption>[ (<time>)]`, with the
# icons of `LogLevel.icon` and `reportJob`, the verbs of `JobAction.verb` (`Build/Job/Basic.lean`)
# and `Canceled`, and the times of `reportJob.formatTime` (`Lake/Build/Run.lean:169-212`). A summary
# line is one that `reportResult` prints (`Lake/Build/Run.lean:388-403`).
_forget_store_log() {
  "$PYTHON" - "$@" <<'PY'
import json
import os
import re
import sys

mode, path = sys.argv[1], sys.argv[2]
JOB = re.compile(
    "^(?:\u2139|\u26a0|\u2716|\u2298|\u2714) \\[[0-9]+/[0-9]+\\](?: \\(Optional\\))? "
    "(Running|Ran|Reusing|Reused|Replaying|Replayed|Unpacking|Unpacked|Fetching|Fetched|"
    "Checking|Checked|Building|Built|Canceled) (.*)$".encode())
COUNTER = re.compile(rb" \[[0-9]+/[0-9]+\]")
TIME = re.compile(rb" \((?:[0-9]+ms|[0-9]+\.[0-9]s|[0-9]+s)\)$")
SUMMARY = re.compile(
    rb"^(?:Build completed successfully \([0-9]+ jobs?\)\.|All targets up-to-date \([0-9]+ jobs?\)\."
    rb"|Nothing to build\.|Some required targets logged failures:)$")
FAILURES = b"Some required targets logged failures:"

with open(path, "rb") as f:
    lines = f.read().splitlines(keepends=True)

def body(line):
    return line[:-1] if line.endswith(b"\n") else line

def strip_time(line):
    content = body(line)
    if JOB.match(content):
        content = TIME.sub(b"", content)
    return content + line[len(body(line)):]

def text(b):
    return b.decode("utf-8", "surrogateescape")

def modules():
    # The module names of the job lines, by verb
    names = {}
    for line in lines:
        m = JOB.match(body(strip_time(line)))
        if m and re.fullmatch(rb"[A-Za-z_][A-Za-z0-9_.']*", m.group(2)):
            names.setdefault(m.group(1), set()).add(m.group(2))
    return names

def listing(names):
    return b"".join(name + b"\n" for name in sorted(names))

out = sys.stdout.buffer
if mode == "durations":
    out.write(b"".join(strip_time(line) for line in lines))
elif mode == "modules":
    out.write(listing(modules().get(sys.argv[3].encode(), ())))
elif mode == "modules-all":
    names = modules()
    for verb in sys.argv[4:]:
        with open(os.path.join(sys.argv[3], verb + ".modules"), "wb") as f:
            f.write(listing(names.get(verb.encode(), ())))
elif mode == "normalize":
    # Each record is one line of JSON: a run of job blocks (each a job line and the payload lines
    # under it, whole) as a sorted list, the target list under a failure header as a sorted list,
    # and every other line in order. A summary line ends the run of job blocks before it.
    records = []
    blocks = []
    block = None
    failures = None
    def end_failures():
        global failures
        if failures is not None:
            records.append(["failed-targets", sorted(failures)])
            failures = None
    def end_blocks():
        global block, blocks
        if block is not None:
            blocks.append(block)
            block = None
        if blocks:
            records.append(["job-blocks", sorted(blocks)])
            blocks = []
    for line in lines:
        line = strip_time(line)
        if JOB.match(body(line)):
            end_failures()
            if block is not None:
                blocks.append(block)
            block = [text(COUNTER.sub(b"", line, count=1))]
        elif SUMMARY.match(body(line)):
            end_blocks()
            end_failures()
            records.append(["line", text(line)])
            if body(line) == FAILURES:
                failures = []
        elif failures is not None and line.startswith(b"- "):
            failures.append(text(line))
        elif block is not None:
            block.append(text(line))
        else:
            end_failures()
            records.append(["line", text(line)])
    end_blocks()
    end_failures()
    for record in records:
        out.write(json.dumps(record, ensure_ascii=True).encode() + b"\n")
else:
    sys.exit("unknown mode: " + mode)
PY
}

# normalize_log LOG: LOG without job durations and `[n/m]` counters, with job blocks and the
# failed-target list in a canonical order (see `_forget_store_log`).
normalize_log() { _forget_store_log normalize "$1"; }

# built_modules LOG [VERB]: the sorted module names of LOG's job lines with VERB (default `Built`).
built_modules() { _forget_store_log modules "$1" "${2:-Built}"; }

# strip_job_durations LOG: LOG with only the durations of its job lines removed.
strip_job_durations() { _forget_store_log durations "$1"; }

# _forget_store_inventory RUN: `<class>\t<path>` for each file and symbolic link under RUN/build,
# sorted by path; writes the paths alone to RUN/paths.
_forget_store_inventory() {
  "$PYTHON" - "$1" <<'PY'
import os
import sys

run = sys.argv[1]
root = os.path.join(run, "build")
paths = []
for top, dirs, files in os.walk(root):
    for name in files + [d for d in dirs if os.path.islink(os.path.join(top, d))]:
        paths.append(os.path.relpath(os.path.join(top, name), root).replace(os.sep, "/"))
paths.sort(key=lambda p: p.encode("utf-8", "surrogateescape"))

def kind(path):
    full = os.path.join(root, path)
    if os.path.islink(full):
        return "symlink"
    if not os.path.isfile(full):
        return "special"
    for suffix, name in ((".trace", "trace"), (".hash", "hash"), (".stamps", "stamp"), (".lock", "lock")):
        if path.endswith(suffix):
            return name
    if path.startswith("bin/"):
        return "executable"
    if path.startswith(("lib/", "ir/")):
        return "output"
    return "other"

with open(os.path.join(run, "paths"), "w") as f:
    f.writelines(path + "\n" for path in paths)
for path in paths:
    print(kind(path) + "\t" + path)
PY
}

# compare_builds LEFT RIGHT: 0 if the runs are equal; otherwise prints each difference, sets
# COMPARE_WHY to a summary, and returns 1. Writes its intermediate files into both runs.
compare_builds() {
  local left=$1 right=$2 run verb path name skip
  local -a why=() verbs=(Built Replayed Unpacked Reused Fetched Checked)
  COMPARE_WHY=
  for run in "$left" "$right"; do
    [ -f "$run/rc" ] && [ -f "$run/log" ] && [ -d "$run/build" ] || {
      COMPARE_WHY="$run is not a captured run"; echo "compare_builds: $COMPARE_WHY"; return 2;
    }
  done
  if ! cmp -s "$left/rc" "$right/rc"; then
    echo "compare_builds: exit codes differ: $(cat "$left/rc") vs $(cat "$right/rc")"
    why+=("exit codes differ")
  fi
  _forget_store_log modules-all "$left/log" "$left" "${verbs[@]}" &&
    _forget_store_log modules-all "$right/log" "$right" "${verbs[@]}" || {
      COMPARE_WHY="could not read the logs"; return 2;
    }
  for verb in "${verbs[@]}"; do
    if ! diff -u "$left/$verb.modules" "$right/$verb.modules"; then
      echo "compare_builds: $verb modules differ"
      why+=("$verb modules differ")
    fi
  done
  normalize_log "$left/log" > "$left/normalized.log" &&
    normalize_log "$right/log" > "$right/normalized.log" || {
      COMPARE_WHY="could not normalize the logs"; return 2;
    }
  if ! diff -u "$left/normalized.log" "$right/normalized.log"; then
    echo "compare_builds: normalized logs differ"
    why+=("normalized logs differ")
  fi
  for run in "$left" "$right"; do
    _forget_store_inventory "$run" > "$run/inventory" || {
      COMPARE_WHY="could not list $run/build"; return 2;
    }
    echo "# inventory of $run/build (class, path)"
    cat "$run/inventory"
  done
  if ! diff -u "$left/inventory" "$right/inventory"; then
    echo "compare_builds: build paths differ"
    why+=("build paths differ")
  fi
  # A path in only one run is reported above; compare the bytes of every path in both.
  while IFS= read -r path; do
    [ -e "$right/build/$path" ] || [ -L "$right/build/$path" ] || continue
    skip=false
    for name in "${FORGET_STORE_BYTE_EXCLUSIONS[@]}"; do
      if [ "$path" = "$name" ]; then skip=true; fi
    done
    if "$skip"; then
      echo "# bytes not compared: $path"
    elif ! cmp -s "$left/build/$path" "$right/build/$path"; then
      echo "compare_builds: file bytes differ: $path"
      why+=("file bytes differ: $path")
    fi
  done < "$left/paths"
  if [ "${#why[@]}" -gt 0 ]; then
    COMPARE_WHY=${why[0]}
    for name in "${why[@]:1}"; do COMPARE_WHY="$COMPARE_WHY; $name"; done
    return 1
  fi
}

# capture_build RUN WS CMD...: runs CMD, keeping its exit code and its stdout and stderr in RUN,
# and copies WS/.lake/build to RUN/build (a copy: Lake hard-links outputs to its cache).
capture_build() {
  local run=$1 ws=$2 rc
  shift 2
  rm -rf "$run" && mkdir -p "$run/build" || return 1
  echo '$' "$@"
  if "$@" > "$run/log" 2>&1; then rc=0; else rc=$?; fi
  echo "$rc" > "$run/rc"
  cat "$run/log"
  echo "exit code $rc"
  if [ -d "$ws/.lake/build" ]; then
    cp -R "$ws/.lake/build/." "$run/build/" || return 1
  fi
}
