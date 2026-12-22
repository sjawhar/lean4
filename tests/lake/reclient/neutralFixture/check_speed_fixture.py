#!/usr/bin/env python3
"""Check compiler output before recording speed-arm action digests.

Scratch-only capture tool for usekey-part-format6-md and usekey-v28-md v2 at e586a3074118.
This checks fixture framing and bindings, not Lake's closure verdict or joined key.
Run after a real, released compiler has executed this manifest action.
"""

import argparse
import hashlib
import json
from pathlib import Path
import re


HEADER_KEYS = (
    "extra", "flat", "importedClosures", "importer", "importerE", "importerEHead",
    "importerHead", "olean", "oleanSha", "private", "refused", "rows", "rowsData",
    "rowsDataModules", "rowsExact", "server", "uncovered", "usage", "version", "views",
)
PART = "usekey.part"
COMPACT = "usage.compact"
VIEWS = "usekey.views"
HEAD_KEYS = ("closure", "imports", "moduleDigest", "table")
READS = "reads.json"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def is_digest(value):
    return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{32}", value) is not None


def is_name(value):
    return isinstance(value, list) and all(
        isinstance(component, str) or (type(component) is int and component >= 0)
        for component in value
    )


def sha128(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()[:32]


def check_header(part_path, views_path, olean, usage, outputs, olean_path, import_count):
    raw_header, newline, tail = part_path.read_bytes().partition(b"\n")
    require(newline, "usekey.part has no header terminator")
    header = json.loads(raw_header.decode("utf-8"))
    require(isinstance(header, dict), "usekey.part header must be a JSON object")
    version = header.get("version")
    require(type(version) is int and version == 6, f"usekey.part: expected version 6, got {version!r}")
    require(not tail, "usekey.part must contain only the header and its terminator")
    require(tuple(header) == HEADER_KEYS, "usekey.part: unexpected fields or field order")
    for key in ("extra", "importedClosures"):
        require(isinstance(header[key], list), f"usekey.part: {key} must be an array")
    require(type(header["flat"]) is bool, "usekey.part: flat must be a boolean")
    rows = header["rows"]
    require(isinstance(rows, str) and re.fullmatch(r"[0-9a-f]*", rows) is not None,
            "usekey.part: rows must be lowercase hex")
    require(len(rows) == import_count, "usekey.part: rows must have one digit per importArts module")
    require(all(digit == "0" or int(digit, 16) & 1 for digit in rows),
            "usekey.part: rows contains flags without a closure row")
    for key in ("rowsData", "rowsDataModules"):
        require(is_digest(header[key]), f"usekey.part: {key} must be a digest")
    require(type(header["rowsExact"]) is bool, "usekey.part: rowsExact must be a boolean")
    for row in header["extra"]:
        require(isinstance(row, list) and len(row) == 2 and is_name(row[0])
                and (row[1] is None or is_digest(row[1])),
                "usekey.part: extra entries must be [name, digest|null]")
    require(is_digest(header["olean"]), "usekey.part: olean must be a digest")
    for key in ("private", "server"):
        present = olean_path + "." + key in outputs
        require(is_digest(header[key]) if present else header[key] is None,
                f"usekey.part: {key} does not match the declared .olean.{key} output")
    require(header["refused"] is None and header["uncovered"] is None,
            f"fixture did not produce an accepted usage-key part: {header['refused']!r}")
    private = header["importer"]
    exported = header["importerE"]
    require(type(private) is int and private > 0, "usekey.part: private importer length must be positive")
    require(exported is None or (type(exported) is int and exported > 0),
            "usekey.part: exported importer length must be positive or null")
    views = views_path.read_bytes()
    require(is_digest(header["views"]) and header["views"] == hashlib.sha256(views).hexdigest()[:32],
            "usekey.views digest does not match header")
    require(len(views) == private + (exported or 0), "usekey.part: importer segment lengths differ from header")
    segments = [json.loads(views[:private])]
    if exported is not None:
        segments.append(json.loads(views[private:]))
    require(all(isinstance(view, dict) for view in segments), "usekey.part: importer view is not an object")
    closures = header["importedClosures"]
    require(all(isinstance(row, list) and len(row) == 2 and is_name(row[0])
                and is_digest(row[1]) for row in closures),
            "usekey.part: importedClosures entries must be [name, digest]")
    # The part keeps this field at the top level; Lake puts it into the private head.
    require(segments[0].get("importedClosures") == closures,
            "usekey.views: private view importedClosures disagrees with the derived head")
    require(exported is not None or header["importerEHead"] is None,
            "usekey.part: importerEHead must be null with no exported view")
    for view, label, head_key in zip(
        segments, ("private", "exported"), ("importerHead", "importerEHead"),
    ):
        head = header[head_key]
        require(isinstance(head, dict) and tuple(head) == HEAD_KEYS
                and all(is_digest(head[key]) for key in HEAD_KEYS),
                f"usekey.part: malformed {head_key}")
        require(all(view.get(key) == head[key] for key in HEAD_KEYS),
                f"usekey.views: {label} view disagrees with {head_key}")
    require(header["oleanSha"] == sha128(olean), "usekey.part: oleanSha does not match emitted .olean")
    require(header["usage"] == sha128(usage), "usekey.part: usage digest does not match emitted .usage")
    sidecar = json.loads(usage.read_text(encoding="utf-8"))
    require(isinstance(sidecar, dict), ".usage must be an object")
    marker = "recorderHeapFailure"
    failure = sidecar.get(marker)
    if failure is not None:
        require(isinstance(failure, str) and re.fullmatch(r"recorder heap not reserved: [0-9]+", failure),
                ".usage recorderHeapFailure must name the reservation error")
        require(sidecar.get("noskip") is True, ".usage recorderHeapFailure requires noskip")
    for view in segments:
        require((marker in view) == (failure is not None) and view.get(marker) == failure,
                "usekey.part: importer recorderHeapFailure disagrees with .usage")
    return header


def fallback_pins(usage, import_arts):
    sidecar = json.loads(usage.read_text(encoding="utf-8"))
    require(isinstance(sidecar, dict) and isinstance(sidecar.get("closureFlat"), list),
            ".usage closureFlat: expected an array")
    closure = sidecar["closureFlat"]
    rows = {}
    for row in closure:
        require(isinstance(row, list) and len(row) == 8 and is_name(row[0])
                and all(type(row[i]) is bool for i in (1, 2, 3, 5))
                and type(row[4]) is int and 0 <= row[4] <= 2
                and all(row[i] is None or is_digest(row[i]) for i in (6, 7)),
                ".usage closureFlat: malformed row")
        rows[tuple(row[0])] = (row[3], row[5])
    pins = []
    for name, artifacts in import_arts.items():
        require(isinstance(artifacts, list), "setup importArts must contain artifact arrays")
        if len(artifacts) <= 1:
            continue
        # S2 fixtures use ordinary dotted module names; do not guess escaped Name spellings.
        require(re.fullmatch(r"[A-Za-z_][A-Za-z_0-9]*(?:\.[A-Za-z_][A-Za-z_0-9]*)*", name),
                f"unsupported fixture module name {name!r}")
        components = name.split(".")
        row = rows.get(tuple(components))
        if not closure or (row is not None and not row[0]):
            pins.append([components, True])
        elif row is not None and row[1]:
            pins.append([components, False])
    return pins


def check_action(manifest, module, exec_root):
    require(manifest.get("usage") is True, "speed fixture must enable usage recording")
    action = manifest["actions"][module]
    argv, outputs = action["argv"], action["output_paths"]
    olean = argv[argv.index("-o") + 1]
    usage = olean.removesuffix(".olean") + ".usage"
    usage_flag = f"--usage={usage}"
    flags = [usage_flag, f"--usekey={PART}", f"--usage-compact={COMPACT}", f"--usekey-views={VIEWS}"]
    require(all(argv.count(flag) == 1 for flag in flags), "speed fixture must use each usage flag once")
    i = argv.index(usage_flag)
    require(argv[i:i + len(flags)] == flags, "expected consecutive --usage, --usekey, --usage-compact, --usekey-views")
    require(argv[-1] == f"--reads={READS}", "--reads=reads.json must be the last argument")
    required = {olean, usage, usage.removesuffix(".usage") + ".resolved", PART, COMPACT, VIEWS, READS}
    require(required <= set(outputs), f"undeclared speed fixture outputs: {sorted(required - set(outputs))}")
    cwd = exec_root / manifest["working_directory"]
    for output in required:
        require((cwd / output).is_file(), f"compiler did not write {output}")
    sysroot = Path(argv[4]).parent.parent
    reads = json.loads((cwd / READS).read_text(encoding="utf-8"))
    require(
        reads.get("sysroot") == str(sysroot) and reads.get("libDir") == str(sysroot / "lib" / "lean"),
        f"read-record compiler identity differs from Action: {reads.get('sysroot')!r}, {reads.get('libDir')!r}; expected {sysroot}",
    )
    setup_path = cwd / argv[argv.index("--setup") + 1]
    setup = json.loads(setup_path.read_text(encoding="utf-8"))
    import_arts = setup.get("importArts", {})
    require(isinstance(import_arts, dict), "setup importArts must be an object")
    header = check_header(cwd / PART, cwd / VIEWS, cwd / olean, cwd / usage, outputs, olean, len(import_arts))
    if not header["rowsExact"]:
        pins = fallback_pins(cwd / usage, import_arts)
        print(".usage closureFlat pins:", json.dumps(pins, separators=(",", ":")))
    print(f"{module}: usekey.part format 6 verified; usekey.views, usage.compact and reads.json present")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("module")
    parser.add_argument("exec_root", type=Path)
    args = parser.parse_args()
    try:
        manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
        check_action(manifest, args.module, args.exec_root)
    except (KeyError, IndexError, TypeError, OSError, ValueError) as e:
        parser.exit(1, f"{args.module}: {e}\n")


if __name__ == "__main__":
    main()
