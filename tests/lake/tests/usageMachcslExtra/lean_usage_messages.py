"""lean_messages.py for a release that keeps usage records: run `lean --usage`, and also keep Lake's view of its records.

Usage: lean_usage_messages.py MESSAGES DIGESTS --usage-records IFC PINS IDENTITY [--cwd DIR] LEAN [ARG...]

This is lean_messages.py (MESSAGES, DIGESTS, `--cwd` and the exit status are its) with two more files. It is a file of
its own because a wrapper's bytes are an input of every `lean` action that runs it: any edit to lean_messages.py
would change the key of every Lean action, of every release. A release without `usage`
(rules/toolchains/lean_releases.bzl) runs lean_messages.py alone, so its actions keep their keys; only a release with
`usage`, whose `--usage` changes every action anyway, runs this file. IFC, PINS and IDENTITY are relative to the
directory this runs in, as MESSAGES and DIGESTS are. IDENTITY is the file of the module's usage-index identity, one
line (rules/lean/tools/usage_identities.py), or `-` for none.

LEAN runs with LEAN_PATH as its whole environment (COMPILE_ENVIRONMENT): the usage-index key covers each variable of
the compile's environment (rules/lean/usage_cutoff.bzl), and Buck2 gives the action more than the rule sets, such as
BUCK_SCRATCH_PATH, a path of the target's own; a variable LEAN does not see cannot change what it writes.

LEAN's arguments hold exactly one `--usage P` (or `--usage=P`): Lean writes its usage record to P and its `.resolved`
record to P with its final `.usage` replaced by `.resolved`, P relative to DIR. After LEAN succeeds, both must exist
and the `.usage` must be a JSON object; then this writes:

* IFC, Lake's importer view of the record (importer_view; Lake's `UsageSidecar.importerJson`, the `importer` object of
  its `.usekey`): the `.usage` object restricted to the keys of IMPORTER, each value as the record holds it. A key the
  record lacks (a version 14 record has no `ext*`, `ownTheorems` or `headerDigest`) is left out.
* PINS, what binds the records to the compile that wrote them: `{"module": the `name` of LEAN's `--setup` file (null
  without one), "identity": IDENTITY's line (null for `-`), "usage" and "resolved": the digests of the two records,
  "extra": {module: "<sha256>:<size>" or null}}`. A verdict keeps the module only when PINS names it, its identity in
  that build and the two records it was given (tools/usage_cutoff/UsageVerdict.lean). `extra` holds the `.olean` that
  each module of the record's `extra` list (each element `[name, isMeta]`, a name the JSON array of its components) was
  read from, as Lake's `.usekey` pins it (`UsekeySidecar.extra`), the module the name's components joined with `.`.
  Its `.olean` is the one Lean reads:
  the first file of the module's first level in the `importArts` of LEAN's `--setup` file, which Lean takes first, else
  `<entry>/<A/B/C>.olean` for the first entry of the `LEAN_PATH` environment variable (`os.pathsep`-separated) where
  that file exists. The setup file, the paths it names and a relative entry are relative to DIR. A toolchain module
  is found in its release's `lib/lean`, an entry of every Buck module's `LEAN_PATH`, and is pinned like any other (a
  verdict reads only the pins of workspace modules); null means the module is in no entry. A name component that is
  not a nonempty string without `.` or `/` is an error: a module name has none.

Both are compact JSON with sorted keys, written whole or not at all as lean_messages.py writes its files, and DIGESTS
also gets their digests and those of the two records, as `usage`, `resolved`, `ifc` and `pins`. A missing record, a
missing or second `--usage`, or a record that is not of this form exits 1 and publishes no DIGESTS.
"""

import json
import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from lean_messages import file_digest, outputs, publish  # beside this file, also in its Buck run tree

# The variables of LEAN's environment, all that the usage-index key covers of it.
COMPILE_ENVIRONMENT = ("LEAN_PATH",)

# The keys of Lake's `UsageSidecar.importerJson` (sjawhar/lean4 src/lake/Lake/Build/UsageCutoff.lean at fb2398bc40,
# lines 495-513), and the record's format `version`.
IMPORTER = frozenset({"closure", "extDecls", "extInsts", "extMods", "extScopes", "headerDigest", "importedClosures",
                      "indirect", "moduleDigest", "own", "ownTheorems", "provides", "providesDigest", "specKeys",
                      "version"})


class RecordError(Exception):
    """A usage record that is missing or not of the form this reads."""


def option(argv: list[str], flag: str) -> list[str]:
    """Every value of `flag` among LEAN's arguments, as `flag VALUE` or `flag=VALUE`."""
    values = []
    for i, arg in enumerate(argv[1:], 1):
        if arg == flag:
            if i + 1 >= len(argv):
                raise RecordError(f"{flag} has no value")
            values.append(argv[i + 1])
        elif arg.startswith(flag + "="):
            values.append(arg[len(flag) + 1 :])
    return values


def read_json(path: str):
    try:
        with open(path, "rb") as f:
            return json.loads(f.read().decode("utf-8"))
    except (UnicodeError, ValueError) as error:
        raise RecordError(f"{path} is not JSON: {error}") from None


def module_name(entry) -> list[str]:
    """The components of the module of an `extra` element, `[name, isMeta]`."""
    if not (isinstance(entry, list) and len(entry) == 2 and isinstance(entry[0], list) and entry[0]
            and isinstance(entry[1], bool)):
        raise RecordError(f"an extra entry is not [name, isMeta]: {entry!r}")
    for part in entry[0]:
        if not isinstance(part, str) or not part or "." in part or "/" in part or os.sep in part:
            raise RecordError(f"an extra module name has a component that is not a plain string: {entry[0]!r}")
    return entry[0]


def setup_file(argv: list[str], cwd: str | None):
    """LEAN's `--setup` file, read, or None without one."""
    setups = option(argv, "--setup")
    if not setups:
        return None
    if len(setups) > 1:
        raise RecordError(f"LEAN has {len(setups)} --setup files")
    return read_json(os.path.join(cwd or "", setups[0]))


def import_oleans(argv: list[str], cwd: str | None) -> dict[str, str]:
    """The `.olean` of each module of the `importArts` of LEAN's `--setup` file: the first file of its first level."""
    setups = option(argv, "--setup")
    if not setups:
        return {}
    arts = setup_file(argv, cwd)
    arts = arts.get("importArts", {}) if isinstance(arts, dict) else None
    if not isinstance(arts, dict):
        raise RecordError(f"{setups[0]} has no importArts object")
    oleans = {}
    for name, levels in arts.items():
        if not (isinstance(levels, list) and levels and isinstance(levels[0], list) and levels[0]
                and isinstance(levels[0][0], str)):
            raise RecordError(f"{setups[0]}: importArts of {name} has no .olean")
        oleans[name] = os.path.join(cwd or "", levels[0][0])
    return oleans


def pins(record: dict, argv: list[str], cwd: str | None) -> dict[str, str | None]:
    extra = record.get("extra")
    if not isinstance(extra, list):
        raise RecordError(f"the usage record has no extra list: {extra!r}")
    oleans = import_oleans(argv, cwd)
    lean_path = [os.path.join(cwd or "", entry) for entry in os.environ.get("LEAN_PATH", "").split(os.pathsep) if entry]
    found = {}
    for entry in extra:
        parts = module_name(entry)
        name = ".".join(parts)
        if name in found:
            continue
        path = oleans.get(name)
        if path is None:
            below = os.path.join(*parts) + ".olean"
            path = next((p for p in (os.path.join(d, below) for d in lean_path) if os.path.exists(p)), None)
        found[name] = file_digest(path) if path is not None else None
    return found


def compact(value) -> bytes:
    """`value` as compact JSON with sorted keys, in UTF-8."""
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def importer_view(record: dict) -> bytes:
    """The contents of IFC for the usage record `record`: its IMPORTER keys, each value as the record holds it."""
    return compact({key: value for key, value in record.items() if key in IMPORTER})


def usage_records(argv: list[str], cwd: str | None, identity: str | None) -> tuple[str, str, bytes, bytes]:
    """The `.usage` and `.resolved` LEAN wrote, and the contents of IFC and PINS (`identity` the module's, or None)."""
    paths = option(argv, "--usage")
    if len(paths) != 1:
        raise RecordError(f"LEAN has {len(paths)} --usage paths, not one")
    if not paths[0].endswith(".usage"):
        raise RecordError(f"the --usage path {paths[0]} does not end with .usage")
    usage = os.path.join(cwd or "", paths[0])
    resolved = usage[: -len(".usage")] + ".resolved"
    for path in (usage, resolved):
        if not os.path.isfile(path):
            raise RecordError(f"lean wrote no {path}")
    record = read_json(usage)
    if not isinstance(record, dict):
        raise RecordError(f"{usage} is not a JSON object")
    setup = setup_file(argv, cwd)
    module = setup.get("name") if isinstance(setup, dict) else None
    if module is not None and not isinstance(module, str):
        raise RecordError(f"the --setup file's name is not a string: {module!r}")
    binding = {"extra": pins(record, argv, cwd), "identity": identity, "module": module,
               "resolved": file_digest(resolved), "usage": file_digest(usage)}
    return usage, resolved, importer_view(record), compact(binding)


def main() -> int:
    args = sys.argv[1:]
    cwd = None
    if len(args) < 6 or args[2] != "--usage-records":
        print(__doc__, file=sys.stderr)
        return 2
    messages, digests, ifc, pins_file, identity_file = args[0], args[1], args[3], args[4], args[5]
    args = args[6:]
    if len(args) > 1 and args[0] == "--cwd":
        cwd, args = args[1], args[2:]
    if not args or args[0] == "--cwd":
        print(__doc__, file=sys.stderr)
        return 2
    argv = args
    status = 0
    try:
        def run(out):
            nonlocal status
            environment = {name: os.environ[name] for name in COMPILE_ENVIRONMENT if name in os.environ}
            status = subprocess.run(argv, stdout=out, cwd=cwd, env=environment).returncode
        publish(messages, run)
        with open(messages, "rb") as written:
            sys.stdout.buffer.write(written.read())
        sys.stdout.flush()
        if status == 0:
            files = outputs(argv, messages, cwd)
            identity = None
            if identity_file != "-":
                with open(identity_file, encoding="ascii") as f:
                    identity = f.read()
                if not identity.endswith("\n") or "\n" in identity[:-1]:
                    raise RecordError(f"{identity_file} is not one identity line")
                identity = identity[:-1]
            usage, resolved, ifc_bytes, pins_bytes = usage_records(argv, cwd, identity)
            publish(ifc, lambda out: out.write(ifc_bytes))
            publish(pins_file, lambda out: out.write(pins_bytes))
            files.update(usage=usage, resolved=resolved, ifc=ifc, pins=pins_file)
            record = {kind: file_digest(path) for kind, path in sorted(files.items())}
            publish(digests, lambda out: out.write(json.dumps(record, separators=(",", ":")).encode()))
    except (OSError, RecordError) as error:
        print(f"lean_usage_messages: {error}", file=sys.stderr)
        return status if status > 0 else 1
    return status if status >= 0 else 128 - status


if __name__ == "__main__":
    sys.exit(main())
