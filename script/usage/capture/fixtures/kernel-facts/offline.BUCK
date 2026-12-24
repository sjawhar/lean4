load("//rules:cached_test.bzl", "cached_test", "test_genrule")
load("//rules:file_tree.bzl", "KERNEL_CHECKOUT_FILES", "checkout_tree")
load("//rules/toolchains:lean_releases.bzl", "lean_release")
load(":kernel_graph.bzl", "build_test_image", "kernel_build", "kernel_lean_sources", "kernel_reference_inputs", "pinned_kernel_source")

http_file(
    name = "pyelftools_wheel",
    urls = ["https://files.pythonhosted.org/packages/af/43/700932c4f0638c3421177144a2e86448c0d75dbaee2c7936bda3f9fd0878/pyelftools-0.32-py3-none-any.whl"],
    sha256 = "013df952a006db5e138b1edf6d8a68ecc50630adbd0d83a2d41e7f846163d738",
    out = "pyelftools-0.32-py3-none-any.whl",
    visibility = ["//tools/buck:pyelftools"],
)

pinned_kernel_source(
    name = "kernel_source",
    revision = "03d32b1c954d8d3304f24ac3d60f4b43208f9116",
    generation = "1797797248058629",
    sha256 = "cda277161c665b95f6ca1841ebef26bf8f5a888d233e124e98c1e2c596a22c5f",
    size = 262407783,
)

pinned_kernel_source(
    name = "kernel_source_0438",
    revision = "2ef7ded896e669989bd8d3a22ba0380db6282924",
    generation = "1797809811639550",
    sha256 = "f2caa2fcbe67b4d89e0f63b29647a693476537694eb380b32f0a2ac1a30b5e5b",
    size = 262396696,
)

checkout_tree(
    name = "kernel_revision_0438",
    files = "//:checkout_files",
    side = "head",
    pattern = r"^tools/linux/image-d17987f4/machcsl-source$",
)

genrule(
    name = "kernel_headers_0438",
    srcs = {
        "archive": ":kernel_source_0438[archive]",
        "revision": ":kernel_source_0438[revision]",
        "record": ":kernel_revision_0438",
        "extract.py": "extract_kernel_headers.py",
    },
    out = "linux-0438",
    cmd = """
set -e
cmp "$SRCDIR/revision" "$SRCDIR/record/tools/linux/image-d17987f4/machcsl-source"
/usr/bin/python3 -IB "$SRCDIR/extract.py" "$SRCDIR/archive" "$OUT"
""",
)

kernel_reference_inputs(
    name = "kernel_reference_inputs",
    archive = "frozen-0439-kernel-inputs.tar.gz",
)

kernel_build(
    name = "kernel_reference",
    archive = ":kernel_source[archive]",
    revision = ":kernel_source[revision]",
    frozen_snapshot = ":kernel_reference_inputs",
    script = "tools/ut/build_kernel_action.sh",
    config = "tools/linux/image-c466f699/config",
    image_revision = "tools/linux/image-c466f699/machcsl-source",
    exec_compatible_with = ["//platforms:ut"],
)

# The active kernel's inputs equal the frozen 0439 inputs (kernel_bundle_test), so both names share one build.
alias(
    name = "kernel",
    actual = ":kernel_reference",
    visibility = ["PUBLIC"],
)

checkout_tree(
    name = "kernel_bundle_live_files",
    files = KERNEL_CHECKOUT_FILES,
    side = "head",
    pattern = (
        r"^tools/(?:linux/(?:busybox/busybox(?:\.links|\.sha256)?|image-c466f699/machcsl-source|" +
        r"initramfs/(?:gen-list\.sh|group|initramfs\.list|inittab|passwd|workload\.sh))|" +
        r"ut/(?:build_kernel_action\.sh|kernel\.config))$"
    ),
)

test_genrule(
    name = "kernel_bundle_test",
    test_files = ["tools/ut/kernel_bundle.py"],
    srcs = {
        "live": ":kernel_bundle_live_files",
        "bundle": "frozen-0439-kernel-inputs.tar.gz",
        "kernel_bundle.py": "kernel_bundle.py",
    },
    out = "passed",
    cmd = '/usr/bin/python3 -IB "$SRCDIR/kernel_bundle.py" check --root "$SRCDIR/live" --bundle "$SRCDIR/bundle" > "$OUT"',
    env = {"LC_ALL": "C", "TZ": "UTC"},
    visibility = ["PUBLIC"],
)

# gen_lean.py and dump_kernel.py write their Lean files through the module writer (tools/modulize/leanfile.py, what it
# imports and the move's tables that decide the form), which each program tree holds beside them.
checkout_tree(
    name = "kernel_initramfs_program",
    files = KERNEL_CHECKOUT_FILES,
    side = "head",
    pattern = (
        r"^tools/(?:linux/(?:elfsec\.py|busybox/busybox\.sha256|initramfs/(?:gen_lean\.py|group|inittab|passwd|" +
        r"workload\.sh))|ci/cilib/(?:__init__|vcs)\.py|vcs\.sh|" +
        r"(?:imgdump|lean_source|check_import_tiers|lakefile_lean_options)\.py|ci/statement\.py|" +
        r"modulize/(?:(?:leanfile|rules|rewrite|records|ilean|scope|lakelog|data|gcs|rflcheck|excepted|base_private)\.py|" +
        r"writers\.tsv|move\.json|excepted\.txt))$"
    ),
    visibility = ["//tools/buck:main_release_recut_checkout_test_action"],
)

genrule(
    name = "kernel_initramfs",
    srcs = {
        "program": ":kernel_initramfs_program",
        "vmlinux": ":kernel[vmlinux]",
        "pyelftools.whl": ":pyelftools_wheel",
    },
    out = "InitramfsRecs.lean",
    cmd = 'PYTHONPATH="$SRCDIR/pyelftools.whl" /usr/bin/python3 -B "$SRCDIR/program/tools/linux/initramfs/gen_lean.py" "$SRCDIR/vmlinux" > "$OUT"',
    visibility = ["PUBLIC"],
)

checkout_tree(
    name = "kernel_dump_program",
    files = KERNEL_CHECKOUT_FILES,
    side = "head",
    pattern = (
        r"^(?:lean-toolchain|tools/(?:(?:dump_kernel|dump_image|imgdump|lean_source|lean_header_edit|check_import_tiers|" +
        r"lakefile_lean_options|ci/cilib/(?:__init__|vcs))\.py|vcs\.sh|mmu-virt\.dts|lcheck/Header\.lean|ci/statement\.py|" +
        r"linux/(?:dump-min\.sh|(?:check_alt_dt|elfsec)\.py|(?:used-syms|pending-syms)\.txt|hand-syms\.tsv)|" +
        r"modulize/(?:(?:leanfile|rules|rewrite|records|ilean|scope|lakelog|data|gcs|rflcheck|excepted|base_private)\.py|" +
        r"writers\.tsv|move\.json|excepted\.txt)))$"
    ),
    visibility = ["//tools/buck:main_release_recut_checkout_test_action"],
)

genrule(
    name = "kernel_dump",
    srcs = {
        "script": "dump_kernel_action.sh",
        "program": ":kernel_dump_program",
        "lean": "root//rules/toolchains:installation[portable]",
        "vmlinux": ":kernel[vmlinux]",
        "config": ":kernel[config]",
        "revision": ":kernel_source[revision]",
        "pyelftools.whl": ":pyelftools_wheel",
    },
    out = "kernel-dump",
    cmd = """
export LEAN_HEADER_EDIT_LEAN=`realpath -m -- "$SRCDIR/lean"`/bin/lean
bash "$SRCDIR/script" "$SRCDIR/program" "$SRCDIR/vmlinux" "$SRCDIR/config" "$SRCDIR/revision" "$SRCDIR/pyelftools.whl" "$OUT"
""",
    env = {"LC_ALL": "C", "TZ": "UTC"},
    exec_compatible_with = ["//platforms:ut"],
    visibility = ["PUBLIC"],
)

# Only the historical dump guard takes these pinned bytes; proofs take kernel_dump.
checkout_tree(
    name = "kernel_reference_image",
    files = "//:checkout_files",
    side = "head",
    pattern = r"^tools/linux/image-c466f699/(?:vmlinux|config|machcsl-source)$",
)

genrule(
    name = "kernel_reference_dump",
    srcs = {
        "script": "dump_kernel_action.sh",
        "program": ":kernel_dump_program",
        "lean": "root//rules/toolchains:installation[portable]",
        "reference": ":kernel_reference_image",
        "pyelftools.whl": ":pyelftools_wheel",
    },
    out = "kernel-dump",
    cmd = """
export LEAN_HEADER_EDIT_LEAN=`realpath -m -- "$SRCDIR/lean"`/bin/lean
reference="$SRCDIR/reference/tools/linux/image-c466f699"
bash "$SRCDIR/script" "$SRCDIR/program" "$reference/vmlinux" "$reference/config" \
    "$reference/machcsl-source" "$SRCDIR/pyelftools.whl" "$OUT"
""",
    env = {"LC_ALL": "C", "TZ": "UTC"},
    exec_compatible_with = ["//platforms:ut"],
    visibility = ["PUBLIC"],
)

# `-c kernel_facts.offline=<label>`: the KernelFacts sources come from an offline release's package (the
# `.kernel-facts/{SHA256.json,src/}` that tools/main_release ships and Lake reads with MACHCSL_KERNEL_FACTS_OFFLINE=1),
# not from the kernel. <label> names a directory target that holds the package, for example
# `root//.kernel-facts:package` with `.kernel-facts/BUCK` holding
# `filegroup(name = "package", srcs = glob(["SHA256.json", "src/**"]), visibility = ["PUBLIC"])`.
# kernel_facts_offline checks and installs it with the release's own tools/ut/verify_offline_kernel_facts.py, run as
# the lakefile's gen_KernelFacts runs it, so Buck and Lake take one package one way; a file that differs from its pin
# fails the action and the build. Unset, the graph is as before: the sources come from :kernel_dump and
# :kernel_initramfs.
_OFFLINE_KERNEL_FACTS = read_config("kernel_facts", "offline", "")

kernel_lean_sources(
    name = "kernel_lean_sources",
    dump = ":kernel_facts_offline[dump]" if _OFFLINE_KERNEL_FACTS else ":kernel_dump",
    records = ":kernel_facts_offline[records]" if _OFFLINE_KERNEL_FACTS else ":kernel_initramfs",
    visibility = ["PUBLIC"],
)

# The verifier finds the repository root from the installer's own path (materialize_kernel_lean.py `ROOT`), so both
# are copied, not linked, into a root of their own, with the package at `.kernel-facts`, where it reads it.
[genrule(
    name = "kernel_facts_offline",
    srcs = {
        "materialize_kernel_lean.py": "materialize_kernel_lean.py",
        "package": _OFFLINE_KERNEL_FACTS,
        "verify_offline_kernel_facts.py": "verify_offline_kernel_facts.py",
    },
    outs = {"dump": ["dump"], "records": ["InitramfsRecs.lean"]},
    cmd = """set -eu
root=$(realpath "$TMP")/root
mkdir -p "$root/tools/ut"
cp -L "$SRCDIR/verify_offline_kernel_facts.py" "$SRCDIR/materialize_kernel_lean.py" "$root/tools/ut/"
cp -rL "$SRCDIR/package" "$root/.kernel-facts"
python3 -IB "$root/tools/ut/verify_offline_kernel_facts.py"
mkdir -p "$OUT/dump/Linux"
cp -r "$root/.lake/kernel-gen/Linux/Image" "$OUT/dump/Linux/Image"
cp "$root/.lake/kernel-gen/Linux/Model/InitramfsRecs.lean" "$OUT/InitramfsRecs.lean"
""",
    env = {"LC_ALL": "C", "TZ": "UTC"},
) for _ in ([1] if _OFFLINE_KERNEL_FACTS else [])]

kernel_lean_sources(
    name = "kernel_reference_sources",
    dump = ":kernel_reference_dump",
    visibility = ["//ci/test/generated_firmware:combined_dump", "//tools/buck:checks_selftest_action"],
)

checkout_tree(
    name = "kernel_dump_verifier_program",
    files = "//:checkout_files",
    side = "head",
    pattern = r"^(?:lean-toolchain|tools/(?:lcheck/Header\.lean|(?:linux/check_dump_elf|imgdump|lean_header_edit|lean_source|ci/cilib/(?:__init__|vcs))\.py|vcs\.sh))$",
)

checkout_tree(
    name = "kernel_initramfs_proof_pins",
    files = "//:checkout_files",
    side = "head",
    pattern = r"^Linux/Model/InitramfsImage\.lean$",
)

genrule(
    name = "kernel_dump_provenance",
    srcs = {
        "dump": ":kernel_dump",
        "sources": ":kernel_lean_sources",
        "vmlinux": ":kernel[vmlinux]",
        "records_program": ":kernel_initramfs_program",
        "proof": ":kernel_initramfs_proof_pins",
        "program": ":kernel_dump_verifier_program",
        "pyelftools.whl": ":pyelftools_wheel",
        "lean-verified": "//rules/toolchains:installation",
    },
    out = "kernel-dump.log",
    cmd = """
set -e
lean=$(exe root//rules/toolchains:installation)
work=`mktemp -d`
trap 'rm -rf "$work"' EXIT
live="$SRCDIR/dump/Linux/Image"
sources="$SRCDIR/sources/Linux"
cmp "$live/KernelData.lean" "$sources/Image/KernelData.lean"
diff -qr "$live/Data" "$sources/Image/Data"
PYTHONPATH="$SRCDIR/pyelftools.whl" /usr/bin/python3 -B \
    "$SRCDIR/records_program/tools/linux/initramfs/gen_lean.py" \
    --proof-extent "$SRCDIR/proof/Linux/Model/InitramfsImage.lean" "$live/KernelImage.lean" \
    "$SRCDIR/vmlinux" > "$work/InitramfsRecs.lean"
cmp "$work/InitramfsRecs.lean" "$sources/Model/InitramfsRecs.lean"
PATH="${lean%/lean}:$PATH" /usr/bin/python3 -IB "$SRCDIR/program/tools/linux/check_dump_elf.py" \
    --dump "$live" --elf "$SRCDIR/vmlinux" --complete > "$OUT" 2>&1 || { cat "$OUT" >&2; exit 1; }
""",
    env = {"LC_ALL": "C", "TZ": "UTC", "LEAN_HEADER_EDIT_LEAN": lean_release().prefix + "/bin/lean"},
    visibility = ["PUBLIC"],
)

_IMAGE_INPUTS = (
    r"tests/(?:(?:audit|deleted|early|include|link|region)/.*|manifest\.tsv|expected-warn\.tsv|images/0439/list(?:-v8\.35a)?\.tsv)" +
    r"|tools/ut/(?:build\.sh|(?:elf|gen|kunit|kunit_names|link|linked_refs|lock|refcheck|retarget|walker)\.py)" +
    r"|tools/(?:(?:imgdump|ci/cilib/(?:__init__|vcs))\.py|vcs\.sh)"
)

checkout_tree(
    name = "test_image_inputs",
    files = "//:checkout_files",
    side = "head",
    pattern = "^(?:" + _IMAGE_INPUTS + r"|tests/(?:kunit/.*|layout\.lock))$",
)

build_test_image(
    name = "test_image",
    script = "build_test_image_action.sh",
    inputs = ":test_image_inputs",
    kernel = ":kernel[tree]",
    headers_0438 = ":kernel_headers_0438",
    exec_compatible_with = ["//platforms:ut"],
    visibility = ["PUBLIC"],
)

checkout_tree(
    name = "layers_fixture_inputs",
    files = "//:checkout_files",
    side = "head",
    pattern = "^(?:" + _IMAGE_INPUTS + r"|tools/ut/layer_selftest\.py)$",
)

_LAYERS_ENV = {"LC_ALL": "C", "PATH": "/theorem/llvm-bin:/usr/local/bin:/usr/bin:/bin", "TZ": "UTC"}

[
    genrule(
        name = "layers_" + case + "_fixture",
        metadata = {"ci.test_files": ["tools/ut/layer_selftest.py"]},
        srcs = {
            "script": "build-layer-fixture.sh",
            "repo": ":layers_fixture_inputs",
            "kernel": ":kernel_reference[tree]",
        },
        outs = {"layout": ["layout"]},
        cmd = 'bash "$SRCDIR/script" ' + case + ' "$SRCDIR/repo" "$SRCDIR/kernel" "$OUT"',
        env = _LAYERS_ENV,
        exec_compatible_with = ["//platforms:ut"],
    )
    for case in ["base", "probe"]
]

checkout_tree(
    name = "layers_probe_checker",
    files = "//:checkout_files",
    side = "head",
    pattern = r"^tools/ut/(?:elf|linked_refs|lock|walker)\.py$",
)

test_genrule(
    name = "layers_test",
    test_files = ["tools/ut/test-layers.sh"],
    srcs = {
        "base": ":layers_base_fixture",
        "test-layers.sh": "test-layers.sh",
        "test-layers-v833.sha256": "test-layers-v833.sha256",
        "test-layers-relocs.sha256": "test-layers-relocs.sha256",
    },
    out = "passed",
    cmd = """
set -e
bash "$SRCDIR/test-layers.sh" base "$SRCDIR/base"
touch "$OUT"
""",
    env = _LAYERS_ENV,
    exec_compatible_with = ["//platforms:ut"],
    visibility = ["PUBLIC"],
)

test_genrule(
    name = "layers_probe_test",
    test_files = ["tools/ut/test-layers.sh"],
    srcs = {
        "base_layout": ":layers_base_fixture[layout]",
        "probe": ":layers_probe_fixture",
        "checker": ":layers_probe_checker",
        "test-layers.sh": "test-layers.sh",
    },
    out = "passed",
    cmd = """
set -e
bash "$SRCDIR/test-layers.sh" probe "$SRCDIR/base_layout" "$SRCDIR/probe" "$SRCDIR/checker/tools/ut/lock.py"
touch "$OUT"
""",
    env = _LAYERS_ENV,
    exec_compatible_with = ["//platforms:ut"],
    visibility = ["PUBLIC"],
)

_FROZEN_C1_INPUTS = _IMAGE_INPUTS + r"|tests/mutants/force/(?:c1-SHA256|c1-manifest\.patch)|tools/ut/force\.py"

checkout_tree(
    name = "frozen_c1_inputs",
    files = "//:checkout_files",
    side = "head",
    pattern = "^(?:" + _FROZEN_C1_INPUTS + ")$",
)

checkout_tree(
    name = "force_inputs",
    files = "//:checkout_files",
    side = "head",
    pattern = "^(?:" + _FROZEN_C1_INPUTS + r"|tools/(?:ut/test_force_inputs|buck/run_tests)\.py)$",
)

genrule(
    name = "frozen_c1",
    srcs = {"repo": ":frozen_c1_inputs", "kernel": ":kernel_reference[tree]"},
    out = "frozen-c1",
    cmd = """
set -e
work=`mktemp -d`
trap 'rm -rf "$work"' EXIT
/usr/bin/python3 -IB "$SRCDIR/repo/tools/ut/force.py" build-base "$SRCDIR/repo/tests" "$SRCDIR/kernel" "$work" "$OUT"
""",
    env = {"LC_ALL": "C", "PATH": "/theorem/llvm-bin:/usr/local/bin:/usr/bin:/bin", "TZ": "UTC"},
    exec_compatible_with = ["//platforms:ut"],
)

test_genrule(
    name = "force_inputs_test",
    test_files = ["tools/ut/test_force_inputs.py"],
    srcs = {"repo": ":force_inputs", "image": ":frozen_c1"},
    out = "passed",
    cmd = """
set -e
UT_C1_IMAGE="$SRCDIR/image" /usr/bin/python3 -IB "$SRCDIR/repo/tools/buck/run_tests.py" \
    "$SRCDIR/repo/tools/ut/test_force_inputs.py" --expect FrozenC1.test_b_suite_cannot_change_frozen_c1_or_its_cached_inputs
touch "$OUT"
""",
    env = {"LC_ALL": "C", "TZ": "UTC"},
    exec_compatible_with = ["//platforms:ut"],
    visibility = ["PUBLIC"],
)

_DECODERS_PROGRAM = (
    r"tests/(?:manifest\.tsv|early/layers/[^/]+/(?:drops|expected-fail)\.tsv)|" +
    r"tools/ut/(?:(?:elf|linked_refs|lock|p2ana|refcheck|verdict|walker)\.py|qemu/analyze-l1680\.py)"
)

checkout_tree(
    name = "decoders_live_inputs",
    files = "//:checkout_files",
    side = "head",
    pattern = "^(?:" + _DECODERS_PROGRAM + r"|tools/ut/test_decoder_coverage\.py)$",
)

checkout_tree(
    name = "decoders_historical_inputs",
    files = "//:checkout_files",
    side = "head",
    pattern = ("^(?:" + _DECODERS_PROGRAM +
               r"|tools/ut/(?:test-decoders(?:\.py|-expected\.json)|test-decoders-record/(?:tables-decoded\.tsv|evidence/rec-on3-b834c2/[^/]+)))$"),
)

# test-decoders.py --piece K runs the sections of its PIECES[K - 1] in one process and writes their record, problems
# included; decoders_historical_partition_test refuses a count that differs from len(PIECES).
_DECODER_PIECES = 5

# The pieces' files, in piece order, under DIRECTORY.
_PIECE_FILES = " ".join(['"$SRCDIR/{{directory}}/{}.json"'.format(piece) for piece in range(1, _DECODER_PIECES + 1)])

_DECODERS_STAGE = """
set -e
work=`mktemp -d`
trap 'rm -rf "$work"' EXIT
checks=`realpath -e "$SRCDIR/stage.sha256"`
mkdir "$work/stage"
tar -xf "$SRCDIR/stage.tar.xz" -C "$work/stage"
(cd "$work/stage" && sha256sum --check --quiet "$checks")
"""

_DECODERS_SRCS = {
    "repo": ":decoders_historical_inputs",
    "stage.tar.xz": "test-decoders-record/b834c8.tar.xz",
    "stage.sha256": "test-decoders-record/b834c8.SHA256",
}

# No Buck2 action or test timeout is set in this repository: --within 100 runs a piece in a process group of its own
# (setsid) and, at 100 s, about three times the slowest piece, stops the whole group and waits until it is empty.
[genrule(
    name = "decoders_historical_{}_run".format(piece),
    srcs = _DECODERS_SRCS,
    out = "piece.json",
    cmd = _DECODERS_STAGE + """
/usr/bin/python3 -B "$SRCDIR/repo/tools/ut/test-decoders.py" --within 100 --piece {piece} "$work/stage" "$work/replay" \\
    > "$work/log" 2>&1 || {{ cat "$work/log" >&2; exit 1; }}
cp "$work/replay/piece.json" "$OUT"
""".format(piece = piece),
    env = {"LC_ALL": "C", "TZ": "UTC"},
    exec_compatible_with = ["//platforms:ut"],
) for piece in range(1, _DECODER_PIECES + 1)]

[test_genrule(
    name = "decoders_historical_{}_test".format(piece),
    test_files = ["tools/ut/test-decoders.py"],
    srcs = {"repo": ":decoders_historical_inputs", "piece.json": ":decoders_historical_{}_run".format(piece)},
    out = "piece.json",
    cmd = '/usr/bin/python3 -B "$SRCDIR/repo/tools/ut/test-decoders.py" --judge {piece} "$SRCDIR/piece.json" >&2 && cp "$SRCDIR/piece.json" "$OUT"'.format(piece = piece),
    env = {"LC_ALL": "C", "TZ": "UTC"},
    exec_compatible_with = ["//platforms:ut"],
) for piece in range(1, _DECODER_PIECES + 1)]

# Every analysis the pieces ran, against the committed list: not only those before a section's first decoder run.
test_genrule(
    name = "decoders_historical_partition_test",
    test_files = ["tools/ut/test-decoders.py"],
    srcs = {"repo": ":decoders_historical_inputs"} | {
        "runs/{}.json".format(piece): ":decoders_historical_{}_run".format(piece)
        for piece in range(1, _DECODER_PIECES + 1)
    },
    out = "partition.log",
    cmd = '/usr/bin/python3 -B "$SRCDIR/repo/tools/ut/test-decoders.py" --partition {} {} > "$OUT" 2>&1 || {{ cat "$OUT" >&2; exit 1; }}'.format(
        _DECODER_PIECES,
        _PIECE_FILES.format(directory = "runs"),
    ),
    env = {"LC_ALL": "C", "TZ": "UTC"},
    exec_compatible_with = ["//platforms:ut"],
)

# The report of the judged pieces, in the form of one whole run. It needs every piece's file, each with exactly the
# analyses its piece is assigned, and judges nothing else.
genrule(
    name = "decoders_historical",
    srcs = {"repo": ":decoders_historical_inputs"} | {
        "pieces/{}.json".format(piece): ":decoders_historical_{}_test_action".format(piece)
        for piece in range(1, _DECODER_PIECES + 1)
    },
    out = "decoders.log",
    cmd = '/usr/bin/python3 -B "$SRCDIR/repo/tools/ut/test-decoders.py" --report {} > "$OUT"'.format(
        _PIECE_FILES.format(directory = "pieces"),
    ),
    env = {"LC_ALL": "C", "TZ": "UTC"},
    exec_compatible_with = ["//platforms:ut"],
)

# decoders.log as written, byte for byte, against the report in tools/ut/test-decoders-expected.json.
test_genrule(
    name = "decoders_historical_report_test",
    test_files = ["tools/ut/test-decoders.py"],
    srcs = {"repo": ":decoders_historical_inputs", "decoders.log": ":decoders_historical"},
    out = "report.log",
    cmd = '/usr/bin/python3 -B "$SRCDIR/repo/tools/ut/test-decoders.py" --compare-report "$SRCDIR/decoders.log" > "$OUT" 2>&1 || { cat "$OUT" >&2; exit 1; }',
    env = {"LC_ALL": "C", "TZ": "UTC"},
    exec_compatible_with = ["//platforms:ut"],
)

genrule(
    name = "decoders_live",
    metadata = {"ci.test_files": ["tools/ut/test_decoder_coverage.py"]},
    srcs = {"repo": ":decoders_live_inputs", "image": ":test_image"},
    out = "decoders-live.log",
    cmd = """
set -e
work=`mktemp -d`
trap 'rm -rf "$work"' EXIT
/usr/bin/python3 -B "$SRCDIR/repo/tools/ut/test_decoder_coverage.py" "$SRCDIR/image" "$work/replay" > "$OUT" 2>&1 ||
    { cat "$OUT" >&2; exit 1; }
""",
    env = {"LC_ALL": "C", "TZ": "UTC"},
    exec_compatible_with = ["//platforms:ut"],
)

filegroup(
    name = "decoders_results",
    srcs = {"historical.log": ":decoders_historical", "live.log": ":decoders_live"},
)

cached_test(
    name = "decoders_test",
    action = ":decoders_results",
    visibility = ["PUBLIC"],
)

# //tools/stack:su_table_compiled_test writes each fixture's tests/layout.lock with lock.py, which imports walker.py.
export_file(name = "lock_py", src = "lock.py", visibility = ["PUBLIC"])
export_file(name = "walker_py", src = "walker.py", visibility = ["PUBLIC"])

filegroup(
    name = "whole_files",
    srcs = glob(["**", "**/.*", "**/.*/**"]),
    visibility = ["PUBLIC"],
)

# SliceTies imports only Lean, so this check needs no project oleans or images.
test_genrule(
    name = "slice_ties_check",
    srcs = {"SliceTies.lean": "SliceTies.lean", "lean-verified": "//rules/toolchains:installation"},
    out = "slice_ties.log",
    cmd = '"{}/bin/lean" "$SRCDIR/SliceTies.lean" > "$OUT" 2>&1 || {{ cat "$OUT" >&2; exit 1; }}'.format(lean_release().prefix),
    visibility = ["PUBLIC"],
)

export_file(name = "SliceTies.lean", visibility = ["//tools/classlist:"])
export_file(name = "kept-modules.tsv", visibility = ["//tools/checks/declarations:"])
