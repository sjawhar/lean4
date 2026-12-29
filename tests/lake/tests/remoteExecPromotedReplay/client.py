#!/usr/bin/env python3
"""Lake's reclient tools (`bootstrap`, `rewrapper`, `remotetool`) in front of the worker of
`../remoteExec/fake_lean_remote.py`: this Lake starts these three programs and reads no LAKE_REMOTE_EXEC_CLIENT.

  client.py --install DIR   puts the three programs in DIR (links to this file) and the launcher beside them

SERVICE_SKEW: a file. While it exists, every action runs with `PROMOTED_REPLAY_SIDE=service`, a variable that Lake does
not send: a worker on which the same action gives other bytes.

REWRAPPER_STATUS_LOG: a file taking a line `<target>\t<status>` for each action, with the status of its action log.

STREAM_LOST_TARGET: a target name. Its action runs, and the action log is that of a client that could not fetch the
result's streams: REMOTE_ERROR, with the action's digest and those of its streams, but no downloaded bytes.
"""
import json, os, shutil, sys, tempfile, time
from pathlib import Path


def flags_and_command(args):
    end = args.index("--") if "--" in args else len(args)
    return dict(a.removeprefix("--").partition("=")[::2] for a in args[:end]), args[end + 1:]


def worker_path(path):
    if path == "w": return ""
    if not path.startswith("w/"): raise ValueError(f"not a path of the action's root: {path!r}")
    return path[2:]


def names(flags, key):
    return [p for p in flags.get(key, "").split(",") if p]


def request(flags, argv):
    root, inputs = Path(flags["exec_root"]), []
    for path in Path(flags["input_list_paths"]).read_text().splitlines() + names(flags, "inputs"):
        if not (root / path).is_dir(): inputs.append({"rel": worker_path(path), "path": str(root / path)})
    for line in Path(flags["virtual_inputs_list_paths"]).read_text().splitlines():
        entry = dict(pair.split("=", 1) for pair in line.split(","))
        inputs.append({"rel": worker_path(entry["path"]), "digest": entry["digest"]})
    env = {name: os.environ[name] for name in names(flags, "env_var_allowlist")}
    if os.path.exists(os.environ.get("SERVICE_SKEW", "")): env["PROMOTED_REPLAY_SIDE"] = "service"
    return {"argv": argv, "env": env, "inputs": inputs, "target": flags["command_id"],
            "outputs": [worker_path(p) for p in names(flags, "output_files")],
            "platform": dict(part.split("=", 1) for part in names(flags, "platform")),
            "timeoutSecs": int(flags["exec_timeout"].removesuffix("s")), "workingDirectory": ""}


def action_log(path, target, status, completion, result, message=""):
    lines = ["result: {", f"\tstatus: {status}", f"\texit_code: {result.get('exitCode', 0)}",
             f"\tmsg: {json.dumps(message)}", "}", "remote_metadata: {"]
    for key in ("action", "stdoutDigest", "stderrDigest"):
        if result.get(key):
            name = {"action": "action_digest", "stdoutDigest": "stdout_digest", "stderrDigest": "stderr_digest"}[key]
            lines.append(f"\t{name}: {json.dumps(result[key])}")
    for out in result.get("outputs") or []:
        for kind, value in (("digests", json.dumps(out["digest"])), ("is_executable", str(out["executable"]).lower())):
            lines += [f"\toutput_file_{kind}: {{", f"\t\tkey: {json.dumps(out['rel'])}", f"\t\tvalue: {value}", "\t}"]
    Path(path).write_text("\n".join(lines + ["}", f"completion_status: {completion}", ""]))
    if target and os.environ.get("REWRAPPER_STATUS_LOG"):
        with open(os.environ["REWRAPPER_STATUS_LOG"], "a") as f: f.write(f"{target}\t{status}\n")


def rewrapper(worker, flags, argv):
    p, log = request(flags, argv), flags["action_log"]
    # The probe asks the worker for its Lean's revision; its row in the log is no module's run
    probe = argv[1:] == ["--githash"]
    target = None if probe else p["target"]
    if not probe: worker.append(worker.LOG, {"method": "run", "params": p, "t": time.time()})
    try:
        result = worker.run(p, flags["remote_accept_cache"] == "false")
    except worker.Err as err:
        code = {"UNAVAILABLE": "Unavailable", "INVALID": "InvalidArgument", "TIMEOUT": "DeadlineExceeded"}.get(
            err.error["code"], "Internal")
        lost = " NOT_FOUND " + " ".join(err.error["missing"]) if err.error.get("missing") else ""
        status, completion = ("TIMEOUT", "STATUS_TIMEOUT") if code == "DeadlineExceeded" else \
            ("REMOTE_ERROR", "STATUS_REMOTE_FAILURE")
        action_log(log, target, status, completion, err.error,
                   f"rpc error: code = {code} desc = {err.error['message']}{lost}")
        return 1
    if worker.named("STREAM_LOST_TARGET", target):
        action_log(log, target, "REMOTE_ERROR", "STATUS_REMOTE_FAILURE", result,
                   f"rpc error: code = Internal desc = {target}: fetching the action's stdout failed")
        return 1
    for kind, stream in (("stdout", sys.stdout), ("stderr", sys.stderr)):
        if result.get(kind):
            stream.write(result[kind])
            with tempfile.NamedTemporaryFile(dir=worker.CAS) as blob:
                blob.write(result[kind].encode()); blob.flush(); worker.put(blob.name)
    # The name of each output blob, so that `remotetool` knows which file a download is: Lake downloads to
    # `<dir>/.<root>-<serial>/blob` (Util/Reclient.lean `Reclient.download`), never to the output's own name
    for out in result.get("outputs") or []:
        worker.append(worker.CAS + "/output-names.jsonl", {"hash": out["digest"].split("/")[0], "rel": out["rel"]})
    if result["exitCode"]: action_log(log, target, "NON_ZERO_EXIT", "STATUS_NON_ZERO_EXIT", result)
    elif result["cached"]: action_log(log, target, "CACHE_HIT", "STATUS_CACHE_HIT", result)
    else: action_log(log, target, "SUCCESS", "STATUS_REMOTE_EXECUTION", result)
    return int(bool(result["exitCode"]))


def output_name(worker, digest):
    """The output name that the last action result gave the blob `digest`, or None."""
    names, h = Path(worker.CAS) / "output-names.jsonl", digest.split("/")[0]
    rows = [json.loads(line) for line in names.read_text().splitlines()] if names.exists() else []
    return next((r["rel"] for r in reversed(rows) if r["hash"] == h), None)


def download(worker, flags):
    """`remotetool --operation=download_blob`, with the worker's knobs of a `materialize` applied by the output's name:
    FAKE_DOWN_FILE, FAKE_MATERIALIZE_FAIL `CODE:SUFFIX`, FAKE_MATERIALIZE_FAIL_ONCE and FAKE_LOSE_AFTER_WRITE (the file is
    written, and the answer is lost)."""
    rel = output_name(worker, flags["digest"])
    worker.append(worker.LOG, {"method": "materialize", "params": {"files": [
        {"path": flags["path"], "digest": flags["digest"], "rel": rel}]}, "t": time.time()})
    code, _, suffix = (os.environ.get("FAKE_MATERIALIZE_FAIL") or "").partition(":")
    try:
        worker.check_down()
        if suffix and (rel or flags["path"]).endswith(suffix) and (
                os.environ.get("FAKE_MATERIALIZE_FAIL_ONCE") != "1" or worker.once("mfailed", suffix.replace("/", "%2F"))):
            raise worker.Err(code, f"fake: a materialize of *{suffix} answers {code}")
        shutil.copyfile(worker.blob_path(flags["digest"]), flags["path"])
        if os.environ.get("FAKE_LOSE_AFTER_WRITE"):
            raise worker.Err("UNAVAILABLE", "fake: the connection ended after the files were written")
    except FileNotFoundError:
        print(f"rpc error: code = NotFound desc = {flags['digest']}", file=sys.stderr)
        return 1
    except worker.Err as err:
        code = {"UNAVAILABLE": "Unavailable", "NOT_FOUND": "NotFound", "INVALID": "InvalidArgument"}.get(
            err.error["code"], "Internal")
        print(f"rpc error: code = {code} desc = {err.error['message']}", file=sys.stderr)
        return 1
    return 0


def main():
    here, name = Path(__file__).resolve(), Path(sys.argv[0]).name
    if sys.argv[1:2] == ["--install"]:
        tools = Path(sys.argv[2])
        tools.mkdir(parents=True, exist_ok=True)
        for tool in ("bootstrap", "rewrapper", "remotetool"): (tools / tool).symlink_to(here)
        shutil.copy(here.parent / "lean_messages.py", tools / "lean_messages.py")
        return 0
    if name == "bootstrap": return 0  # no proxy: each `rewrapper` runs its action itself
    flags, argv = flags_and_command(sys.argv[1:])
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(here.parents[1] / "remoteExec"))
    import fake_lean_remote as worker
    os.makedirs(worker.CAS, exist_ok=True)
    if name == "rewrapper": return rewrapper(worker, flags, argv)
    if name != "remotetool" or flags.get("operation") != "download_blob": raise ValueError(f"unknown call {sys.argv}")
    return download(worker, flags)


if __name__ == "__main__":
    sys.exit(main())
