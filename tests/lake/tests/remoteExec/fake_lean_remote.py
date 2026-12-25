#!/usr/bin/env python3
"""fake_lean_remote.py bridge [--socket S]: answers protocol 1 (contract C5.1) on stdio itself, running
each action locally in a scratch input root, for Lake's tests of service mode.

It stands in for `lean-remote bridge` and the daemon behind it, with their lifetime: end of input
means the client is gone, so the requests in flight are cancelled (answered UNAVAILABLE), no write
into the workspace starts after it, a write in progress finishes, and the fake exits once they have
returned. Like a connected bridge, it ignores SIGINT, SIGHUP, SIGTERM and SIGPIPE, so that it
outlives a client killed with its process group.

Its answers have the shapes of the live bridge's (see `recorded/`). A result names its action by a
key over the argv, environment, declared outputs, platform, working directory, `timeoutSecs` and the
input root: each entry's relative path, digest and executable bit. An inline file contributes its
UTF-8 bytes and its `executable` (default false), and is staged with that mode, but not its `path`; a
path input takes its file's mode; a digest input uses the request's `executable`. Neither the mnemonic
nor the target is in the key. An empty stream has no digest;
`outputs` is null when the action wrote no declared output, and `metadata` has the execution's times.
The action cache stores results that exited 0 and compile failures that declare outputs, never ones
that a signal ended. If the CAS lacks an input given only by digest, the bridge answers UNAVAILABLE
with `missing` before it executes the action.

Like the client, it applies the module's `build-remote.json` declaration (or, without that file,
`lean-remote.json`, its former name) to a `LeanModule` run. It
finds the module's root from the source's local path: the first input `src/<Target/Path>.lean` with a
`path`, or else, only if this connection's `hello` answered `inlineSourcePath: true`, the `path` of the
inline file with that rel. Without one, as for an older client's inline source, it applies none. The
source directory is that path without `/<Target/Path>.lean`; the root is the nearest directory at or
above it with `.git`, `lakefile.lean` or `lakefile.toml`. From `<root>/build-remote.json`
(`{"moduleInputs": {MODULE: {...}}}`) it takes `files` and `dirs` (relative to the root) of the module
and of each ancestor module, and for the exact module `importSources` and `memory`. A declared
directory stands for each regular file under it, at any depth. `importSources: true` adds the
source `<source dir>/<Module/Path>.lean`, relative to the root, of each compiled import that the request
sends as `lib/<package>/<Module/Path>.<ext>` (`olean`, `olean.server`, `olean.private`, `ir.sig`, `ir`),
if it exists. Each file is an input at its rel and at `src/<rel>`, with its digest and executable bit,
in the action's input root and its key; `memory` replaces the platform's. A declared file that is
missing, a symlink or not a regular file answers INVALID, and so does a declared directory that is
missing, a symlink or not a directory, or that holds a symlink.

Knobs, all through the environment:
  FAKE_CAS            directory of the content store and the action cache; persists across Lake runs
  FAKE_LOG            file taking one JSON line per request, with the time it came as `t` (seconds
                      since the epoch) and the id of the fake process that got it as `pid`, and after
                      each `hello` its answer as a line `{"answer": "hello", "reachable": …, "t": …,
                      "pid": …}`; `<FAKE_LOG>.actions` takes the action of each `run` that gets one:
                      the fields of its key, each input as `[rel, digest, executable]`. It names no
                      path of this machine, so a test can check that the action a client sends is the
                      same on every machine
  FAKE_UNREACHABLE    `1`: `hello` answers `reachable: false`, as a build service that does not answer
  FAKE_UNREACHABLE_LATER  a file counting connections: `hello` answers `reachable: false` on every
                      connection after the first, as a service that stops answering mid-build
  FAKE_UNVERIFIED_LATER   the same, but every later `hello` answers with the toolchain of another
                      Lean (`toolchainGithash` 000…0, `toolchainVerified: false`)
  FAKE_GITHASH        the Lean githash the service's toolchain reports (default: the client's own
                      `leanGithash`); `toolchainVerified` is true only when it is the client's, as the
                      daemon's toolchain probe decides
  FAKE_OMIT_VERIFIED  `1`: `hello` answers without `toolchainVerified` and `toolchainGithash`
  FAKE_UNVERIFIED    `1`: `hello` reports the client's githash but toolchainVerified is false
  FAKE_HELLO_SEQUENCE `refused-later` or `mismatch-after-outage`: capabilities across connections
  FAKE_HELLO_STATE    the counter file for FAKE_HELLO_SEQUENCE
  FAKE_INLINE_SOURCE_PATH  `0`: `hello` answers without `inlineSourcePath` (default: `true`), as a client
                      that ignores the `path` of an inline source
  FAKE_INLINE_SOURCE_PATH_LATER  a file counting connections: `hello` answers `inlineSourcePath: true` on
                      the first connection and without it on every later one, as a client replaced mid-build
  FAKE_HELLO_DELAY_S  every `hello` answers this many seconds late
  FAKE_FIELDS         `today` (the default: the fields the live bridge sends today) or `new` (also the
                      fields of contract C5.1 v7, `terminationSignal` and `limits`), for the answers
                      of the three knobs below and of FAKE_ENFORCE_TIMEOUT
  FAKE_TIMEOUT_TARGET a target name: its `run` answers TIMEOUT, as an action that ran past its timeout
                      (`new`: the error also has `action`, `terminationSignal`, `limits`, and the digest of
                      the line the action wrote on its stdout before (`killed_streams`), none of its empty
                      stderr)
  FAKE_OOM_TARGET     a target name: its `run` answers a result with exit code -1 and no outputs, as an
                      action that the service killed for its memory (`new`: also `terminationSignal`
                      KILL, `limits` with `oomKills` 1, and that line on `stdout`, with its digest)
  FAKE_DISK_TARGET    the same, as an action that filled its disk (`new`: `limits` with
                      `diskLimitExceeded` true)
  FAKE_ENFORCE_TIMEOUT targets, comma-separated, or `*` for every target: their action is killed at
                      its `timeoutSecs` and answers TIMEOUT as above (`new`: with the digests of the
                      streams it wrote); any other action runs to its end
  FAKE_UNAVAILABLE_TARGET a target name: its `run` answers UNAVAILABLE, as a service that did not answer
  FAKE_UNAVAILABLE_TIMES `TARGET:N`: the first N `run`s of TARGET (counted in any fake on this CAS:
                      `<FAKE_CAS>.unavailable-<TARGET>-<i>`) answer UNAVAILABLE, and later ones run
  FAKE_UPLOAD_TIMEOUT_REPLY_ONCE `TARGET:SECONDS`: the first `run` of TARGET (once in any fake on this CAS:
                      `<FAKE_CAS>.timeout-reply-<TARGET>`) sleeps SECONDS, then returns a simulated UNAVAILABLE
                      upload-timeout reply using the live bridge's message. This tests Lake's reaction at the
                      bridge boundary: no upload occurs and no upload deadline expires. Later runs answer as usual.
  FAKE_ERROR_TARGET   `TARGET:CODE`: TARGET's `run` answers an error with code CODE, any text without `:`
  FAKE_REPLAY_TARGET  a target name: its `run` answers what FAKE_REPLAY_FILE holds, as it is: a
  FAKE_REPLAY_FILE    recorded response line (`recorded/*.json`), or the `result` or `error` of one
  FAKE_EXTRA_OUTPUT_TARGET a target name: its result also names an output that the request did not
                      declare, whose blob is in the CAS
  FAKE_MALFORMED_TARGET a target name: its result's `exitCode` is a string, not a number
  FAKE_READS_TARGET   `TARGET:missing` or `TARGET:v99`: that target's result leaves out the compile's read record
                      (the output `reads.json`), or names in its place the compile's own record with its `version`
                      changed to 99, whose blob is in the CAS, as a bridge that drops `--reads` or a record of
                      another format (only its version tells it apart); the action cache keeps the original result
  FAKE_DROP_ONCE      digests, space-separated: the first `run` that gives one of them as an input by digest
                      answers as if the CAS lacked it, once per digest (the marker
                      `<FAKE_CAS>.dropped-<hash>` records it), as a service that lost blobs
  FAKE_DOWN_FILE      a path: while it exists, the service is down: `hello` answers `reachable: false`
                      and every `run` and `materialize` answers UNAVAILABLE; a test removes it to
                      bring the service back
  FAKE_DOWN_AT_TARGET a target name: its first `run` creates FAKE_DOWN_FILE (once: the marker
                      `<FAKE_DOWN_FILE>.tripped` records it), as a service that stops answering mid-build
  FAKE_MATERIALIZE_FAIL `CODE:SUFFIX`: a `materialize` that names a path ending with SUFFIX answers
                      CODE (UNAVAILABLE, NOT_FOUND, INTERNAL) and writes none of its files
  FAKE_MATERIALIZE_SHORT a path suffix: a `materialize` write of a file whose path ends with it writes only the
                      first 23 bytes of the blob (fewer for a smaller one) at the path and answers INTERNAL, as
                      the native bridge's short read (`short read: 23 of 723 bytes`)
  FAKE_WRONG_OUTPUT_DIGEST `TARGET:KIND`: report a wrong digest for that target's successful output
                      with extension `KIND`, but materialize its original bytes on this connection
  FAKE_ACTION_ENV     `NAME=VALUE`, comma-separated: every action runs with these variables set over the
                      request's `env`, which its key still holds, as a service whose machine differs from the
                      client's (a test of outputs that differ between a local compile and the service's)
  FAKE_SLEEP_MS       sleep this long in every `run`, standing in for the service's latency
  FAKE_INPUT_BARRIER  file prefix: mark <prefix>.ready before reading inputs, wait for <prefix>.go
  FAKE_INPUT_BARRIER_TARGET  if set, restrict the input barrier to this target
  FAKE_INPUT_BARRIER_AFTER  a count N: the first N runs that reach the input barrier pass it without waiting
  FAKE_ANSWER_BARRIER file prefix: mark <prefix>.ran after the action ran or its cached result was
                      found, then wait for <prefix>.answer before answering
  FAKE_ANSWER_BARRIER_TARGET  if set, restrict the answer barrier to this target
  FAKE_MODULE_INPUTS  comma-separated targets whose first input must be the path input
                      `src/<Target/Path>.lean`; answer INVALID otherwise, as the bridge does for a
                      declaration in its `config.json`
  FAKE_CONCURRENT     `1`: answer each request after `hello` on a thread of its own, as the daemon
                      does, so requests overlap (default: one at a time, in order)
  FAKE_INFLIGHT       file taking the most `run` requests that were in progress at once
  FAKE_SLOW_WRITE     a path suffix: a `materialize` write of a file whose path ends with it creates its
  FAKE_SLOW_WRITE_GO  temporary file and finishes only once the input has ended and this file exists
                      (at most 10 min later), as a write in progress when the client goes
  FAKE_PIDFILE        file taking this process's id
  FAKE_DAEMON_S       start a detached child that lives this many seconds and closes every descriptor
                      it inherited, as the daemon `lean-remote bridge` starts; its id goes to
                      `<FAKE_PIDFILE>.daemon`
  FAKE_EXIT_LOG       file taking a line `"end of input <pid>"` (a JSON string, with this process's id)
                      when the fake exits after its input ended (a fake that is killed writes none)
  FAKE_IGNORE_EOF_S   stay this many seconds after end of input before exiting, as a bridge whose
                      daemon does not close the connection
  FAKE_IGNORE_EOF_HELLO_ONLY_S  the same, for a fake that got no request but `hello` (as the bridge
                      of Lake's decision); default FAKE_IGNORE_EOF_S
  FAKE_IMAGE          a directory: the toolchain image this worker runs, named by the digest of its files
                      (`image_digest`, printed by `fake_lean_remote.py image-digest DIR`); a `run` whose
                      platform names another `toolchain` answers INVALID before any cache lookup, as no
                      worker of the service runs an image other than the one its digest names
  FAKE_WORKERS        a directory holding the service's pool of workers (runtime admission): each subdirectory is a
                      worker, in name order, whose `lib` directory goes first on the
                      `LD_LIBRARY_PATH` of every action it runs, so that the host files it maps (a test puts a copy of
                      the host's libm there) are that worker's runtime. A worker registers when it first serves: it
                      measures `lean --runtime-digest` (LAKE_REMOTE_EXEC_SYSROOT's) with its `lib` first and advertises
                      that value as the platform property `runtime`, kept in `<worker>/advertised` across fakes; each
                      registration logs `{"answer": "register", "worker", "runtime"}` to FAKE_LOG. With a pool, `hello`
                      answers `runtimeAdmission: true`; an action whose platform names a `runtime` runs on the first
                      worker that advertises it, after the action-cache lookup, and answers RUNTIME_UNADMITTED when
                      none does; any other action (the runtime probe, a native action) runs on the first worker.
                      A result names the runtime of the worker that ran it as `workerRuntime`, and the fake logs
                      `{"answer": "run", "target", "worker", "runtime", "required"}` to FAKE_LOG. Each action runs with
                      `LEAN_RUNTIME_REFUSAL` naming a fresh file outside its input root: a run under `--require-runtime`
                      whose record there names the runtime the action requires and a measured one that is not it, and
                      that the worker measures now too, is an infrastructure error, whatever the exit code: the
                      answer is RUNTIME_MISMATCH, nothing is cached, stored or returned, and the worker registers again.
                      Any other run, one that exits with 78 included, is the action's result. A `LeanRuntimeProbe`
                      whose measurement is not the worker's advertised runtime is answered with that runtime, and then
                      the worker registers again. A request with `doNotCache` leaves no action-cache entry.
  FAKE_WORKER_NO_CHECK `1`: workers run a compile without its `--require-runtime` argument, as a worker without the
                      per-compile check: a drifted worker's result is cached and returned
  FAKE_WORKER_NO_SCHEDULE `1`: workers schedule by the platform without the `runtime` property: every action runs on
                      the pool's workers in turn (`<FAKE_WORKERS>/.turn` counts)
  FAKE_WORKER_TRUST_EXIT `1`: workers take an exit with 78 under `--require-runtime` as a runtime mismatch, without the
                      refusal's record: a compile's own exit with 78 makes its worker register again
"""
import datetime, hashlib, json, os, queue, shutil, signal, subprocess, sys, tempfile, threading, time

CAS = os.environ["FAKE_CAS"]
LOG = os.environ.get("FAKE_LOG")
SLEEP = float(os.environ.get("FAKE_SLEEP_MS") or 0) / 1000.0
INFLIGHT_FILE = os.environ.get("FAKE_INFLIGHT")
SLOW_WRITE = os.environ.get("FAKE_SLOW_WRITE")
SLOW_WRITE_GO = os.environ.get("FAKE_SLOW_WRITE_GO")
SHORT_WRITE = os.environ.get("FAKE_MATERIALIZE_SHORT")
CANCELLED = "cancelled, because the client closed its connection"
DOWN_FILE = os.environ.get("FAKE_DOWN_FILE")
FIELDS = os.environ.get("FAKE_FIELDS") or "today"
MODULE_INPUTS = set(filter(None, os.environ.get("FAKE_MODULE_INPUTS", "").split(",")))
WRONG_OUTPUT_TARGET, _, WRONG_OUTPUT_KIND = os.environ.get("FAKE_WRONG_OUTPUT_DIGEST", "").rpartition(":")
# The `timeoutSecs` of a request that gives none
DEFAULT_TIMEOUT_S = 3600
# FAKE_DISK_TARGET's `writtenBytes`: the 101 GiB that the recorded disk-limit action (`fill --gib 101`) writes
DISK_FILL_BYTES = 101 << 30
# The workspace's declarations, by the name the client looks for first
WORKSPACE_INPUTS = ("build-remote.json", "lean-remote.json")
IMPORT_EXTS = (".olean", ".olean.server", ".olean.private", ".ir.sig", ".ir")
WORKERS_DIR = os.environ.get("FAKE_WORKERS")
WORKER_NO_CHECK = os.environ.get("FAKE_WORKER_NO_CHECK") == "1"
WORKER_NO_SCHEDULE = os.environ.get("FAKE_WORKER_NO_SCHEDULE") == "1"
WORKER_TRUST_EXIT = os.environ.get("FAKE_WORKER_TRUST_EXIT") == "1"
# The exit code of `lean --require-runtime=HEX` under another runtime (`Lean.ModuleUsage.runtimeMismatchExitCode`)
RUNTIME_MISMATCH_EXIT = 78

_lock = threading.Lock()   # the in-flight counters, the log files and the CAS
_out = threading.Lock()    # whole response lines on stdout
_inflight = 0
_max_inflight = 0
_gone = threading.Event()  # end of input: the client is gone
_wrong_output_digests = {}  # reported digest -> original digest, only for the opt-in fixture
_inline_source_path = False  # this connection's `hello` answered `inlineSourcePath: true`
_workers_lock = threading.Lock()  # the workers' registrations and turns


class Err(Exception):
    """An error answer; `error` is its object, with `missing` only when it names digests (as the bridge's)."""
    def __init__(self, code, message, missing=(), **fields):
        self.error = {"code": code, "message": message, **({"missing": list(missing)} if missing else {}), **fields}


def check_gone():
    if _gone.is_set(): raise Err("UNAVAILABLE", CANCELLED)


def file_digest(p):
    h, n = hashlib.sha256(), 0
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk); n += len(chunk)
    return f"{h.hexdigest()}/{n}"


def bytes_digest(data):
    return f"{hashlib.sha256(data).hexdigest()}/{len(data)}"


def tmp_name(path):
    return f"{path}.fake-{os.getpid()}-{threading.get_ident()}.tmp"


def blob_path(digest):
    """The CAS file of the blob with `digest`."""
    return os.path.join(CAS, digest.split("/")[0])


def put(path):
    d = file_digest(path); dst = blob_path(d)
    if not os.path.exists(dst):
        tmp = tmp_name(dst); shutil.copyfile(path, tmp); os.replace(tmp, dst)
    return d


def append_line(name, line):
    if name:
        with _lock, open(name, "a") as f: f.write(line + "\n")


def append(name, obj):
    append_line(name, json.dumps(obj, sort_keys=True))


def down():
    """Whether the service is down (FAKE_DOWN_FILE exists)."""
    return bool(DOWN_FILE) and os.path.exists(DOWN_FILE)


def check_down():
    if down(): raise Err("UNAVAILABLE", "fake: the service is down")


def image_digest(root):
    """The name of the toolchain image whose files are those under `root`: `sha256:` and the SHA-256 of each regular
    file's path relative to `root` and SHA-256, in path order, as an image's digest binds its content."""
    files = sorted(os.path.relpath(os.path.join(d, f), root) for d, _, fs in os.walk(root) for f in fs)
    h = hashlib.sha256()
    for rel in files:
        with open(os.path.join(root, rel), "rb") as f:
            h.update(f"{rel}\0{hashlib.sha256(f.read()).hexdigest()}\n".encode())
    return "sha256:" + h.hexdigest()


def check_image(p):
    image = os.environ.get("FAKE_IMAGE")
    if not image: return
    runs, asked = image_digest(image), (p.get("platform") or {}).get("toolchain")
    if asked != runs:
        raise Err("INVALID", f"fake: no worker runs the toolchain image {asked}; this one runs {runs}")


def workers():
    """The pool (FAKE_WORKERS): each worker's name and directory, in name order; empty without a pool."""
    if not WORKERS_DIR: return []
    return [(n, os.path.join(WORKERS_DIR, n)) for n in sorted(os.listdir(WORKERS_DIR))
            if os.path.isdir(os.path.join(WORKERS_DIR, n))]


def worker_env(wdir, env):
    """`env` as the worker at `wdir` runs an action with it: the worker's `lib` first on `LD_LIBRARY_PATH`."""
    env = dict(env)
    lib = os.path.join(wdir, "lib")
    env["LD_LIBRARY_PATH"] = lib + (":" + env["LD_LIBRARY_PATH"] if env.get("LD_LIBRARY_PATH") else "")
    return env


def measure(wdir):
    """The runtime of the worker at `wdir` now, as a compile's environment maps it (`lean --runtime-digest`), or "" when
    none is measured."""
    sysroot = os.environ.get("LAKE_REMOTE_EXEC_SYSROOT") or ""
    lean = os.path.join(sysroot, "bin", "lean") if sysroot else "lean"
    env = worker_env(wdir, {"LD_LIBRARY_PATH": os.path.join(sysroot, "lib", "lean")} if sysroot else {})
    out = subprocess.run([lean, "--runtime-digest"], env=env, capture_output=True, text=True)
    return out.stdout.strip() if out.returncode == 0 else ""


def register(wdir):
    """Registers the worker at `wdir` (again): measures its runtime and advertises that value. Returns it."""
    runtime = measure(wdir)
    path = os.path.join(wdir, "advertised")
    tmp = tmp_name(path)
    with open(tmp, "w") as f: f.write(runtime + "\n")
    os.replace(tmp, path)
    append(LOG, {"answer": "register", "worker": os.path.basename(wdir), "runtime": runtime, "pid": os.getpid()})
    return runtime


def refused_runtime(wdir, required, record):
    """Whether the refusal's record at `record` (LEAN_RUNTIME_REFUSAL) shows that the `lean` of the worker at `wdir`
    refused the runtime `required` because the worker runs another one now: it names `required` and a measured runtime
    (or none) that is not `required`, which the worker measures now too. Code of the compile that wrote such a record
    cannot name a runtime the worker does not run."""
    try:
        with open(record) as f: rec = json.load(f)
    except (OSError, ValueError):
        return False
    if not isinstance(rec, dict) or not required or rec.get("required") != required: return False
    measured = rec.get("measured")
    if measured == required: return False
    return (measure(wdir) or None) == measured


def advertised(wdir):
    """The runtime the worker at `wdir` advertises (`<wdir>/advertised`), registering it first if it never was."""
    with _workers_lock:
        path = os.path.join(wdir, "advertised")
        if not os.path.exists(path): return register(wdir)
        with open(path) as f: return f.read().strip()


def next_turn():
    """The next turn of FAKE_WORKER_NO_SCHEDULE, counted in `<FAKE_WORKERS>/.turn` across fakes."""
    with _workers_lock:
        path = os.path.join(WORKERS_DIR, ".turn")
        n = int(open(path).read() or 0) if os.path.exists(path) else 0
        tmp = tmp_name(path)
        with open(tmp, "w") as f: f.write(str(n + 1))
        os.replace(tmp, path)
        return n


def schedule(p):
    """The worker (name, directory, advertised runtime) that runs `p`, or None without a pool (see FAKE_WORKERS)."""
    pool = workers()
    if not pool: return None
    want = (p.get("platform") or {}).get("runtime")
    if WORKER_NO_SCHEDULE:
        name, wdir = pool[next_turn() % len(pool)]
        return name, wdir, advertised(wdir)
    if not want:
        name, wdir = pool[0]
        return name, wdir, advertised(wdir)
    for name, wdir in pool:
        runtime = advertised(wdir)
        if runtime == want: return name, wdir, runtime
    raise Err("RUNTIME_UNADMITTED", f"fake: no worker of the pool advertises the runtime {want}")


def named(var, target):
    """Whether the knob `var` names `target`."""
    v = os.environ.get(var)
    return bool(v) and v == target


def enforced(target):
    """Whether FAKE_ENFORCE_TIMEOUT names `target`."""
    v = os.environ.get("FAKE_ENFORCE_TIMEOUT")
    return bool(v) and (v == "*" or target in v.split(","))


def stream_digests(out, err):
    """The digests of an action's streams, as the bridge gives them: none for an empty stream."""
    return {k: bytes_digest(b) for k, b in (("stdoutDigest", out), ("stderrDigest", err)) if b}


def metadata(queued, started, ended, done):
    """A result's `metadata`: the times (seconds since the epoch) of the execution's steps, and the worker."""
    t = lambda s: datetime.datetime.fromtimestamp(s, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
    return {"queued": t(queued), "workerStart": t(queued), "inputFetchStart": t(queued),
            "inputFetchCompleted": t(started), "executionStart": t(started), "executionCompleted": t(ended),
            "outputUploadStart": t(ended), "outputUploadCompleted": t(done), "workerCompleted": t(done),
            "worker": "fake"}


def limits(oom_kills, written, disk):
    return {"oomKills": oom_kills, "writtenBytes": written, "diskLimitExceeded": disk}


def killed_streams(target):
    """What a killed action of FAKE_TIMEOUT_TARGET, FAKE_OOM_TARGET or FAKE_DISK_TARGET wrote before (`new`): a line
    on its stdout, nothing on its stderr."""
    return f"{target}: started\n".encode(), b""


def timeout_error(p, action, out=b"", err=b"", written=0):
    """The TIMEOUT answer of an action that ran past its timeout."""
    msg = f"{p.get('target')}: the action ran past its timeout"
    if FIELDS != "new": return Err("TIMEOUT", msg)
    return Err("TIMEOUT", msg, action=action, **stream_digests(out, err), terminationSignal="KILL",
               limits=limits(0, written, False))


def killed(target, action, disk):
    """The result of an action that the service killed for its memory or, if `disk`, for filling its disk."""
    now = time.time()
    res = {"action": action, "cached": False, "exitCode": -1, "stdout": "", "stderr": "", "outputs": None,
           "metadata": metadata(now, now, now, now)}
    if FIELDS == "new":
        out, err = killed_streams(target)
        res.update(stdout=out.decode(), stderr=err.decode(), **stream_digests(out, err))
        res["terminationSignal"] = "KILL"
        res["limits"] = limits(0, DISK_FILL_BYTES, True) if disk else limits(1, 0, False)
    return res


def replayed():
    """The answer FAKE_REPLAY_FILE holds: a whole response line, or its result or error object."""
    with open(os.environ["FAKE_REPLAY_FILE"]) as f: rec = json.load(f)
    if "error" in rec or "code" in rec: raise Err(**rec.get("error", rec))
    return rec.get("result", rec)


def undeclared():
    """An output that no request declares, with its blob in the CAS."""
    fd, tmp = tempfile.mkstemp(prefix="fake-undeclared-")
    try:
        with os.fdopen(fd, "wb") as f: f.write(b"fake: an output the request did not declare\n")
        return {"rel": "fake/undeclared.out", "digest": put(tmp), "executable": False}
    finally:
        os.remove(tmp)


def tamper_reads(res, target):
    """`res` as FAKE_READS_TARGET changes it for `target` (see the top); the action cache keeps the original."""
    reads_target, _, mode = (os.environ.get("FAKE_READS_TARGET") or "").rpartition(":")
    if not reads_target or reads_target != target or not res.get("outputs"): return res
    outs = [o for o in res["outputs"] if o["rel"] != "reads.json"]
    if mode == "v99":
        own = [o for o in res["outputs"] if o["rel"] == "reads.json"]
        rec = json.load(open(blob_path(own[0]["digest"]))) if own else {"reads": []}
        rec["version"] = 99
        fd, tmp = tempfile.mkstemp(prefix="fake-reads-")
        try:
            with os.fdopen(fd, "wb") as f: f.write(json.dumps(rec).encode())
            outs.append({"rel": "reads.json", "digest": put(tmp), "executable": False})
        finally:
            os.remove(tmp)
    return dict(res, outputs=outs)


def wait_at_barrier(kind, mark, release, target):
    var = f"FAKE_{kind.upper()}_BARRIER"
    prefix, only = os.environ.get(var), os.environ.get(var + "_TARGET")
    if not prefix or (only and target != only): return
    skip = int(os.environ.get(var + "_AFTER") or 0)
    if skip:
        arrival = 0
        while True:
            try:
                os.close(os.open(f"{prefix}.arrival-{arrival}", os.O_CREAT | os.O_EXCL | os.O_WRONLY))
                break
            except FileExistsError:
                arrival += 1
        if arrival < skip: return
    open(prefix + "." + mark, "w").close()
    release_path = prefix + "." + release
    deadline = time.monotonic() + 30
    while not os.path.exists(release_path):
        if time.monotonic() >= deadline:
            raise Err("TIMEOUT", f"test {kind} barrier was not released")
        if _gone.wait(0.01): check_gone()


def check_module_inputs(p, target):
    if target not in MODULE_INPUTS: return
    src = "src/" + target.replace(".", "/") + ".lean"
    first = p["inputs"][0] if p["inputs"] else {}
    if first.get("rel") != src or not first.get("path"):
        raise Err("INVALID", f'module "{target}": source "{src}" is missing from the first input')


def module_relative(rel):
    """Whether `rel` is a path the client takes as relative: no empty, `.` or `..` component, no `\\` or NUL."""
    return (bool(rel) and not rel.startswith("/") and not any(c in rel for c in "\\\0")
            and all(part not in ("", ".", "..") for part in rel.split("/")))


def source_local_path(p, src):
    """The local path of the module source `src` from which the client finds the module's root (see the top)."""
    first = p["inputs"][0] if p["inputs"] else {}
    if first.get("rel") == src: return first.get("path")
    if not _inline_source_path: return None
    return next((f.get("path") for f in p.get("files", []) if f["rel"] == src), None)


def module_root(local, stem):
    """The root and the source directory (relative to the root, "" for the root itself) that the client finds from
    the source's local path `local`, or None."""
    if not local or not os.path.isabs(local) or local.endswith(("/", "/.")) or ".." in local.split("/"):
        return None
    local, suffix = os.path.normpath(local), f"/{stem}.lean"
    if not local.endswith(suffix): return None
    d = src_dir = local[:-len(suffix)] or "/"
    while True:
        if os.path.lexists(os.path.join(d, ".git")) or any(
                os.path.isfile(os.path.join(d, m)) for m in ("lakefile.lean", "lakefile.toml")):
            rel = os.path.relpath(src_dir, d)
            return d, "" if rel == "." else rel
        if d == "/": return None
        d = os.path.dirname(d)


def import_stem(rel):
    """The module path of a compiled import sent as `lib/<package>/<Module/Path>.<ext>`, or None."""
    artifact = rel[len("lib/"):] if rel.startswith("lib/") else ""
    if not module_relative(artifact) or "/" not in artifact: return None
    module = artifact.split("/", 1)[1]
    return next((module[:-len(e)] for e in IMPORT_EXTS if module.endswith(e) and module_relative(module[:-len(e)])),
                None)


def input_identity(i):
    """The digest and executable bit of an input, as the action key takes them."""
    return file_digest(i["path"]) if i.get("path") else i["digest"], executable(i)


def apply_declaration(p):
    """`p` with its module's `build-remote.json` declaration applied (see the top)."""
    target = p.get("target") or ""
    if p.get("mnemonic") != "LeanModule" or not target: return p
    stem = target.replace(".", "/")
    found = module_root(source_local_path(p, f"src/{stem}.lean"), stem)
    if found is None: return p
    root, src_dir = found
    decl_path = next((d for d in (os.path.join(root, n) for n in WORKSPACE_INPUTS) if os.path.lexists(d)), None)
    if decl_path is None: return p
    parts = target.split(".")
    try:
        with open(decl_path) as f: decls = json.load(f)["moduleInputs"]
        entries = [decls.get(".".join(parts[:n])) or {} for n in range(1, len(parts) + 1)]
        rels = [rel for e in entries for rel in e.get("files", [])]
        dirs = [d for e in entries for d in e.get("dirs", [])]
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as e:
        raise Err("INVALID", f"{decl_path}: {e}")
    for rel in rels:
        local = os.path.join(root, rel) if module_relative(rel) else None
        if not local or os.path.islink(local) or not os.path.isfile(local):
            raise Err("INVALID", f'module "{target}": declared file "{rel}" is missing or not a regular file in {root}')
    for d in dirs:
        local = os.path.join(root, d) if module_relative(d) else None
        if not local or os.path.islink(local) or not os.path.isdir(local):
            raise Err("INVALID", f'module "{target}": declared directory "{d}" is missing or not a directory in {root}')
        for dirpath, dirnames, filenames in os.walk(local):
            dirnames.sort()
            for name in sorted(dirnames + filenames):
                if os.path.islink(os.path.join(dirpath, name)):
                    rel = os.path.relpath(os.path.join(dirpath, name), root)
                    raise Err("INVALID", f'module "{target}": declared directory "{d}" holds the symlink "{rel}"')
            rels += [os.path.relpath(os.path.join(dirpath, name), root) for name in sorted(filenames)
                     if os.path.isfile(os.path.join(dirpath, name))]
    if entries[-1].get("importSources") is True:
        prefix = src_dir + "/" if src_dir else ""
        for i in p["inputs"]:
            imp = import_stem(i["rel"])
            if imp is None: continue
            rel = f"{prefix}{imp}.lean"
            local = os.path.join(root, rel)
            if os.path.islink(local): raise Err("INVALID", f'module "{target}": import source "{rel}" is a symlink')
            if os.path.isfile(local): rels.append(rel)
    taken = {i["rel"]: i for i in p["inputs"]}
    inline = {rel: (bytes_digest(data), x) for rel, data, x in inline_files(p)}
    added = {}
    for rel in dict.fromkeys(rels):
        decl = {"rel": rel, "path": os.path.join(root, rel)}
        mine = input_identity(decl)
        for dest in (rel, "src/" + rel):
            if dest in taken: other = input_identity(taken[dest])
            elif dest in inline: other = inline[dest]
            else:
                added.setdefault(dest, dict(decl, rel=dest)); continue
            if other != mine:
                raise Err("INVALID", f'module "{target}": declared file "{rel}" conflicts with Lake input at "{dest}"')
    platform = p.get("platform")
    if entries[-1].get("memory"): platform = dict(platform or {}, memory=entries[-1]["memory"])
    return dict(p, inputs=p["inputs"] + list(added.values()), platform=platform)


def misreport_output_digests(res):
    # Change only the response; the action cache and CAS keep the original digests.
    for out in res["outputs"] or []:
        if out["rel"].endswith("." + WRONG_OUTPUT_KIND):
            digest = out["digest"]
            wrong = f"{int(digest[0], 16) ^ 1:x}" + digest[1:]
            with _lock:
                _wrong_output_digests[wrong] = digest
            out["digest"] = wrong


def run(p):
    global _inflight, _max_inflight
    check_gone()
    target = p.get("target")
    if DOWN_FILE and named("FAKE_DOWN_AT_TARGET", target):
        with _lock:
            if not os.path.exists(DOWN_FILE + ".tripped"):
                open(DOWN_FILE + ".tripped", "w").close(); open(DOWN_FILE, "w").close()
    check_down()
    check_image(p)
    check_module_inputs(p, target)
    p = apply_declaration(p)
    if named("FAKE_UNAVAILABLE_TARGET", target): raise Err("UNAVAILABLE", f"{target}: the service did not answer")
    times_target, sep, times = (os.environ.get("FAKE_UNAVAILABLE_TIMES") or "").rpartition(":")
    if sep and times_target == target and counted_unavailable(target, int(times)):
        raise Err("UNAVAILABLE", f"{target}: the service did not answer")
    reply_target, sep, reply_s = (os.environ.get("FAKE_UPLOAD_TIMEOUT_REPLY_ONCE") or "").rpartition(":")
    if sep and reply_target == target and first_timeout_reply(target):
        if _gone.wait(float(reply_s)): check_gone()
        raise Err("UNAVAILABLE", "uploading the action's inputs: the wait's bound ran out: the service did not answer "
                  f"within {go_duration(int(reply_s))}: context deadline exceeded")
    error_target, sep, code = (os.environ.get("FAKE_ERROR_TARGET") or "").rpartition(":")
    if sep and error_target == target: raise Err(code, f"{target}: the service answered {code}")
    if named("FAKE_REPLAY_TARGET", target): return replayed()
    if named("FAKE_TIMEOUT_TARGET", target):
        raise timeout_error(p, action_digest(action_key(p)), *killed_streams(target))
    if named("FAKE_OOM_TARGET", target): return killed(target, action_digest(action_key(p)), disk=False)
    if named("FAKE_DISK_TARGET", target): return killed(target, action_digest(action_key(p)), disk=True)
    with _lock:
        _inflight += 1
        if _inflight > _max_inflight:
            _max_inflight = _inflight
            if INFLIGHT_FILE:
                with open(INFLIGHT_FILE, "w") as f: f.write(str(_max_inflight))
    try:
        if SLEEP and _gone.wait(SLEEP): check_gone()
        wait_at_barrier("input", "ready", "go", target)
        res = run_action(p)
        if WRONG_OUTPUT_TARGET and target == WRONG_OUTPUT_TARGET and res["exitCode"] == 0:
            misreport_output_digests(res)
        if named("FAKE_EXTRA_OUTPUT_TARGET", target): res = dict(res, outputs=(res["outputs"] or []) + [undeclared()])
        if named("FAKE_MALFORMED_TARGET", target): res = dict(res, exitCode=str(res["exitCode"]))
        res = tamper_reads(res, target)
        wait_at_barrier("answer", "ran", "answer", target)
        return res
    finally:
        with _lock:
            _inflight -= 1


def executable(i):
    """An input's executable bit: by path its file's mode, as the bridge reads it; by digest the request's."""
    return os.stat(i["path"]).st_mode & 0o111 != 0 if i.get("path") else bool(i.get("executable"))


def inline_files(p):
    return [(f["rel"], f["contents"].encode("utf-8"), f.get("executable") is True) for f in p.get("files", [])]


def action_key(p, files=None):
    """The key of `p`'s action in the action cache: the SHA-256 of the line it logs to FAKE_LOG.actions."""
    act = {k: p.get(k) for k in ("argv", "env", "outputs", "platform", "workingDirectory")}
    act["timeoutSecs"] = p.get("timeoutSecs", DEFAULT_TIMEOUT_S)
    inputs = [[i["rel"], file_digest(i["path"]) if i.get("path") else i["digest"], executable(i)]
              for i in p["inputs"]]
    inputs.extend([rel, bytes_digest(data), x] for rel, data, x in (inline_files(p) if files is None else files))
    inputs.sort()
    act["inputs"] = inputs
    line = json.dumps(act, sort_keys=True)
    append_line(LOG and LOG + ".actions", line)
    return hashlib.sha256(line.encode()).hexdigest()


def action_digest(key):
    """The digest that names the action with `key` in an answer, as the bridge's."""
    return f"{key}/0"


def check_digest_inputs(p):
    """Every input given only by digest is in the CAS, or the answer is UNAVAILABLE naming those it lacks."""
    drops = set(os.environ.get("FAKE_DROP_ONCE", "").split())
    missing = []
    for i in p["inputs"]:
        if i.get("path") or not i.get("digest"): continue
        blob = blob_path(i["digest"])
        if not os.path.exists(blob) or (i["digest"] in drops and first_drop(blob)):
            missing.append(i["digest"])
    if missing:
        raise Err("UNAVAILABLE", f"the build service lacks {len(missing)} input blob(s) given only by digest", missing)


def counted_unavailable(target, n):
    """Whether this `run` of `target` is one of FAKE_UNAVAILABLE_TIMES's first `n`, in any fake on this CAS."""
    for i in range(n):
        try:
            os.close(os.open(f"{os.path.normpath(CAS)}.unavailable-{target}-{i}", os.O_CREAT | os.O_EXCL | os.O_WRONLY))
            return True
        except FileExistsError:
            continue
    return False


def first_timeout_reply(target):
    """Whether this is FAKE_UPLOAD_TIMEOUT_REPLY_ONCE's first simulated reply for this target and CAS."""
    try:
        os.close(os.open(f"{os.path.normpath(CAS)}.timeout-reply-{target}", os.O_CREAT | os.O_EXCL | os.O_WRONLY))
        return True
    except FileExistsError:
        return False


def go_duration(s):
    """`s` seconds as Go prints a duration under an hour (`2m0s`, `5s`), as the bridge's messages do."""
    return f"{s // 60}m{s % 60}s" if s >= 60 else f"{s}s"


def first_drop(blob):
    """Whether this is the first use of FAKE_DROP_ONCE's blob file `blob`, in any fake on this CAS."""
    try:
        os.close(os.open(f"{os.path.normpath(CAS)}.dropped-{os.path.basename(blob)}",
                         os.O_CREAT | os.O_EXCL | os.O_WRONLY))
        return True
    except FileExistsError:
        return False


def kill(proc):
    """Kills an action's process and every process it started (its session)."""
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def tree_bytes(root):
    return sum(os.lstat(os.path.join(d, f)).st_size for d, _, fs in os.walk(root) for f in fs)


def run_action(p):
    files = inline_files(p)
    key = action_key(p, files)
    ac = os.path.join(CAS, "ac", key)
    if os.path.exists(ac) and not p.get("skipCacheLookup"):
        res = json.load(open(ac)); res["cached"] = True; return res
    if p.get("noExecute"): raise Err("NOT_FOUND", "no cached result")
    worker = schedule(p)
    check_digest_inputs(p)
    queued = time.time()
    root = tempfile.mkdtemp(prefix="fake-root-")
    # Where the worker's `lean` records a refusal of `--require-runtime` (LEAN_RUNTIME_REFUSAL): outside the input root
    refusals = tempfile.mkdtemp(prefix="fake-refusal-")
    refusal = os.path.join(refusals, "refusal.json")
    try:
        for i in p["inputs"]:
            dst = os.path.join(root, i["rel"]); os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copyfile(i.get("path") or blob_path(i["digest"]), dst)
            if executable(i): os.chmod(dst, 0o755)
        for rel, data, x in files:
            dst = os.path.join(root, rel); os.makedirs(os.path.dirname(dst), exist_ok=True)
            with open(dst, "wb") as h: h.write(data)
            if x: os.chmod(dst, 0o755)
        for o in p["outputs"]: os.makedirs(os.path.join(root, os.path.dirname(o)), exist_ok=True)
        enforce = enforced(p.get("target"))
        staged = tree_bytes(root) if enforce else 0
        check_gone()
        started = time.time()
        env = dict(p.get("env") or {})
        for item in filter(None, (os.environ.get("FAKE_ACTION_ENV") or "").split(",")):
            name, _, value = item.partition("=")
            env[name] = value
        argv = p["argv"]
        required = (p.get("platform") or {}).get("runtime")
        if worker:
            env = worker_env(worker[1], env)
            env["LEAN_RUNTIME_REFUSAL"] = refusal
            if WORKER_NO_CHECK: argv = [a for a in argv if not a.startswith("--require-runtime=")]
            append(LOG, {"answer": "run", "target": p.get("target"), "worker": worker[0], "runtime": worker[2],
                         "required": required, "t": time.time(), "pid": os.getpid()})
        proc = subprocess.Popen(argv, cwd=root, env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
        deadline = time.monotonic() + p.get("timeoutSecs", DEFAULT_TIMEOUT_S) if enforce else None
        while True:
            try:
                out, err = proc.communicate(timeout=0.05); break
            except subprocess.TimeoutExpired:
                if _gone.is_set():
                    kill(proc); proc.communicate(); check_gone()
                if deadline is not None and time.monotonic() >= deadline:
                    kill(proc); out, err = proc.communicate()
                    raise timeout_error(p, action_digest(key), out, err, max(0, tree_bytes(root) - staged))
        ended = time.time()
        requires = any(a.startswith("--require-runtime=") for a in argv)
        if WORKER_TRUST_EXIT:
            mismatch = requires and proc.returncode == RUNTIME_MISMATCH_EXIT
        else:
            mismatch = requires and refused_runtime(worker[1], required, refusal) if worker else False
        if worker and mismatch:
            # The worker's runtime changed under it: an infrastructure error, not the action's result; the worker
            # withdraws and registers again with what it measures now
            with _workers_lock: register(worker[1])
            raise Err("RUNTIME_MISMATCH", f"fake: worker {worker[0]} advertised the runtime {worker[2]}, but its lean "
                      f"measured another: {err.decode().strip()}")
        if worker and p.get("mnemonic") == "LeanRuntimeProbe" and out.decode().strip() != worker[2]:
            with _workers_lock: register(worker[1])
        outs = [{"rel": o, "digest": put(os.path.join(root, o)), "executable": False}
                for o in p["outputs"] if os.path.exists(os.path.join(root, o))]
        res = {"action": action_digest(key), "cached": False, "exitCode": proc.returncode,
               "stdout": out.decode(), "stderr": err.decode(), **stream_digests(out, err),
               "outputs": outs or None, "metadata": metadata(queued, started, ended, time.time())}
        if worker:
            res["workerRuntime"] = worker[2]
            res["metadata"]["worker"] = worker[0]
        # As the service: a failure is stored only when the action declares outputs, never a kill.
        if (proc.returncode == 0 or (proc.returncode > 0 and p["outputs"])) and not p.get("doNotCache"):
            os.makedirs(os.path.dirname(ac), exist_ok=True)
            tmp = tmp_name(ac)
            with open(tmp, "w") as h: json.dump(res, h)
            os.replace(tmp, ac)
        return res
    finally:
        shutil.rmtree(root, ignore_errors=True)
        shutil.rmtree(refusals, ignore_errors=True)


def materialize(p):
    written = present = nbytes = 0
    check_down()
    fail = os.environ.get("FAKE_MATERIALIZE_FAIL")
    if fail:
        code, suffix = fail.split(":", 1)
        if any(f["path"].endswith(suffix) for f in p["files"]):
            raise Err(code, f"fake: a materialize of *{suffix} answers {code}")
    for f in p["files"]:
        check_gone()                    # no write into the workspace starts after end of input
        digest = f["digest"]
        if WRONG_OUTPUT_TARGET:
            with _lock:
                digest = _wrong_output_digests.get(digest, digest)
        src = blob_path(digest)
        if os.path.exists(f["path"]) and file_digest(f["path"]) == digest:
            present += 1; continue
        if not os.path.exists(src): raise Err("NOT_FOUND", "blob not in the CAS", [f["digest"]])
        os.makedirs(os.path.dirname(f["path"]), exist_ok=True)
        tmp = tmp_name(f["path"])
        if SLOW_WRITE and f["path"].endswith(SLOW_WRITE):
            open(tmp, "wb").close()     # the write has started, and it finishes
            deadline = time.monotonic() + 600
            while not (_gone.is_set() and os.path.exists(SLOW_WRITE_GO)) and time.monotonic() < deadline:
                time.sleep(0.01)
        if SHORT_WRITE and f["path"].endswith(SHORT_WRITE):
            size = int(digest.split("/")[1])
            with open(src, "rb") as h: data = h.read(min(23, max(size - 1, 0)))
            with open(tmp, "wb") as h: h.write(data)
            os.replace(tmp, f["path"])
            raise Err("INTERNAL", f"fake: short read: {len(data)} of {size} bytes of {f['path']}")
        shutil.copyfile(src, tmp)
        if file_digest(tmp) != digest: os.remove(tmp); raise Err("INTERNAL", "digest mismatch")
        os.chmod(tmp, 0o555 if f.get("executable") else 0o444); os.replace(tmp, f["path"])
        written += 1; nbytes += int(digest.split("/")[1])
    return {"written": written, "present": present, "bytes": nbytes}


def hello(p):
    global _inline_source_path
    time.sleep(float(os.environ.get("FAKE_HELLO_DELAY_S") or 0))
    res = hello_answer(p)
    _inline_source_path = res.get("inlineSourcePath") is True
    # The answer too, with its time, so a test can tell when the service answered again, and which
    # connection (fake process) answered
    append(LOG, {"answer": "hello", "reachable": res["reachable"], "t": time.time(), "pid": os.getpid()})
    return res


def hello_answer(p):
    sequence = os.environ.get("FAKE_HELLO_SEQUENCE")
    later = (os.environ.get("FAKE_UNREACHABLE_LATER") or os.environ.get("FAKE_UNVERIFIED_LATER")
             or os.environ.get("FAKE_HELLO_STATE") or os.environ.get("FAKE_INLINE_SOURCE_PATH_LATER"))
    nth = 1
    if later:
        with _lock, open(later, "a+") as f:
            f.seek(0); nth = len(f.read().splitlines()) + 1; f.write("hello\n")
    if down():
        return {"daemonVersion": "fake", "daemonPid": os.getpid(), "reachable": False,
                "reason": "fake: the service is down", "toolchainVerified": False}
    if (os.environ.get("FAKE_UNREACHABLE") == "1" or (nth > 1 and os.environ.get("FAKE_UNREACHABLE_LATER"))
            or (sequence == "mismatch-after-outage" and nth == 1)):
        return {"daemonVersion": "fake", "daemonPid": os.getpid(), "reachable": False,
                "reason": "fake: unreachable", "toolchainVerified": False}
    client = p.get("leanGithash") or ""
    mismatch = nth > 1 and (os.environ.get("FAKE_UNVERIFIED_LATER") or sequence == "mismatch-after-outage")
    githash = "0" * 40 if mismatch else (os.environ.get("FAKE_GITHASH") or client)
    res = {"daemonVersion": "fake", "daemonPid": os.getpid(), "reachable": True,
           "toolchainVerified": bool(githash) and githash == client}
    if WORKERS_DIR: res["runtimeAdmission"] = True
    if githash:
        res["toolchainGithash"] = githash
    else:
        res["reason"] = "fake: no githash to verify the toolchain against"
    if os.environ.get("FAKE_OMIT_VERIFIED") == "1":
        res.pop("toolchainVerified", None); res.pop("toolchainGithash", None)
    if os.environ.get("FAKE_UNVERIFIED") == "1" or (sequence == "refused-later" and nth > 1):
        res["toolchainVerified"] = False
    if os.environ.get("FAKE_INLINE_SOURCE_PATH") != "0" and not (
            nth > 1 and os.environ.get("FAKE_INLINE_SOURCE_PATH_LATER")):
        res["inlineSourcePath"] = True
    return res


def answer(req, greeted):
    """The result of one request, or `Err`. `greeted`: a `hello` came before it (contract C5.1)."""
    m, p = req["method"], req.get("params", {})
    if m == "hello": return hello(p)
    if not greeted: raise Err("INVALID", f"the first request of a connection must be hello, got {m}")
    if m == "digest":
        for x in p["paths"]:
            if not os.path.exists(x): raise Err("INVALID", f"no such file: {x}")
        return {"digests": [file_digest(x) for x in p["paths"]]}
    if m == "run": return run(p)
    if m == "materialize": return materialize(p)
    raise Err("INVALID", f"unknown method {m}")


def respond(req, greeted):
    try:
        return {"id": req["id"], "result": answer(req, greeted)}
    except Err as e:
        return {"id": req["id"], "error": e.error}
    except Exception as e:                                  # never leave a client waiting
        return {"id": req["id"], "error": {"code": "INTERNAL", "message": f"{type(e).__name__}: {e}"}}


def write(resp):
    with _out:
        try:
            sys.stdout.write(json.dumps(resp) + "\n"); sys.stdout.flush()
        except OSError:                 # the client is gone; answers after that go nowhere
            os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())


def main():
    args = sys.argv[1:]
    if len(args) == 2 and args[0] == "image-digest":
        print(image_digest(args[1])); return 0
    if not args or args[0] != "bridge":
        sys.stderr.write(f"usage: {sys.argv[0]} bridge [--socket S] | image-digest DIR\n"); return 2
    if FIELDS not in ("today", "new"):
        sys.stderr.write(f"FAKE_FIELDS must be today or new, not {FIELDS}\n"); return 2
    for s in (signal.SIGINT, signal.SIGHUP, signal.SIGTERM, signal.SIGPIPE): signal.signal(s, signal.SIG_IGN)
    pidfile = os.environ.get("FAKE_PIDFILE")
    if pidfile:
        with open(pidfile, "w") as f: f.write(str(os.getpid()))
    if os.environ.get("FAKE_DAEMON_S"):
        daemon = subprocess.Popen(
            [sys.executable, "-c", "import sys, time; time.sleep(float(sys.argv[1]))", os.environ["FAKE_DAEMON_S"]],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            close_fds=True, start_new_session=True)
        if pidfile:
            with open(pidfile + ".daemon", "w") as f: f.write(str(daemon.pid))
    os.makedirs(CAS, exist_ok=True)
    concurrent = os.environ.get("FAKE_CONCURRENT") == "1"
    work = queue.Queue()                # requests answered in order (not FAKE_CONCURRENT)
    threads = []

    def in_order():
        while (req := work.get()) is not None:
            write(respond(req, True))

    greeted, requests = False, 0
    for line in sys.stdin:
        if not line.strip(): continue
        req = json.loads(line); append(LOG, dict(req, t=time.time(), pid=os.getpid())); requests += 1
        if not greeted:
            write(respond(req, False))
            # C5.1: a connection whose first request is not `hello` gets INVALID and closes.
            if req["method"] != "hello": return 0
            greeted = True
            if not concurrent:
                threads.append(threading.Thread(target=in_order)); threads[-1].start()
        elif concurrent:
            threads.append(threading.Thread(target=lambda r=req: write(respond(r, True))))
            threads[-1].start()
        else:
            work.put(req)
    _gone.set()
    work.put(None)
    for t in threads: t.join()
    stay = os.environ.get("FAKE_IGNORE_EOF_S")
    if requests <= 1: stay = os.environ.get("FAKE_IGNORE_EOF_HELLO_ONLY_S") or stay
    time.sleep(float(stay or 0))
    append(os.environ.get("FAKE_EXIT_LOG"), f"end of input {os.getpid()}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
