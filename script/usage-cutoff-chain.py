#!/usr/bin/env python3
"""Measure what Lake's usage cutoff compiles on one gate run of theorem-labs/machcsl-riscv, per key set (LINUX-4034).

Usage:
  usage-cutoff-chain.py base|fresh|seconds|arm|overhead-before|overhead-head PHASE-FLAGS
  usage-cutoff-chain.py run --phases LIST [--before-toolchain URL#SHA256] PHASE-FLAGS
  usage-cutoff-chain.py report --work DIR... [--out FILE] [--plant-stale] [--heartbeats RUN=VALUE]...
                               [--exceptions FILE] [--pr-runs LIST] [--push-runs LIST] [--mq-runs LIST]
                               [--second-round KEYS] [--read-whole KEYS] [--before-stand-in TEXT]
  usage-cutoff-chain.py gate-run --verdicts FILE --whatran FILE (--repo-bundle FILE | --source-archive C=URL#SHA)
                                 --head SHA --out FILE [--compare DECISIONS] [--closure-parts DECISIONS] [--work DIR]
  usage-cutoff-chain.py causes-check FILE
  usage-cutoff-chain.py agree --replay DIR --module M --work DIR [--arm ARM] [--rule today|b1]
  usage-cutoff-chain.py forkhb --stage1 DIR --tests LIST --out FORK-DIR [--commit SHA --sha256 HEX]
                               [--forced-reservation-failure] [--compile-heap-plant] [--pre-fix-recorder]
  usage-cutoff-chain.py hbcheck FORK-DIR [RUN-DIR] [--exceptions FILE] [--out FILE]
  usage-cutoff-chain.py render-job --name NAME --kind KIND --session ID --session-title TEXT [...] -- HARNESS-ARGS

PHASE-FLAGS: --run RUNID --role implementer|tester --store DIR|gs://BUCKET/PREFIX/ROLE
  (--repo-bundle FILE | --source-archive COMMIT=URL#SHA256...) --base SHA --head SHA --target T... [--base-target T...]
  --toolchain URL --sha256 HEX [--patch FILE --patch-id ID] --work DIR [--abs DIR] and the phase's own flags:
  `fresh` [--heartbeats N|M1,M2...] [--heartbeats-cap M] [--fork-hb FORK-DIR], `seconds` --whatran FILE, `arm`
  [--rules-off KEYS] [--round-keys KEYS]. A target list may be given as @FILE (one module per line). A URL is gs://,
  https:// or a local path.

Each phase is one build of the run's tree through the tree's own tools/lb.sh in one absolute directory (--abs), with
the toolchain first on PATH, LEAN_SYSROOT set, Lake's artifact cache off (LB_BENCHMARK=1, LAKE_ARTIFACT_CACHE=false,
MACHCSL_LAKE_REMOTE=off, LAKE_CACHE_DIR a regular file), LAKE_USAGE_CUTOFF=true and LEAN_NUM_THREADS at the container's
CPU limit (cgroup cpu.max, else the processors; result.json's `build_jobs`):
  base             BASE cold, with decision records; the workspace is then stored as the checkpoint of the arms
  fresh            HEAD cold with LAKE_USAGE_CUTOFF_KEEP=false; with --heartbeats, c-heartbeats' harness half: N modules
                   (those with the most keyed queries, then 50 more of that ranking at a time while they and the fork
                   half of --fork-hb have fewer than 80 files whose median d is not 0, up to --heartbeats-cap modules,
                   1,000 by default, which with --heartbeats is part of the phase's identity) or the listed ones, each
                   compiled alone with and without --usage on hbschedule's schedule; its fork commit is the
                   --toolchain URL's path component after toolchains/
  seconds          the run's seconds table: each module's longest executed compile in the gate's what-ran JSONL, else
                   its time in the fresh build's module-times.tsv
  arm              HEAD over the restored base with LAKE_USAGE_KEYS_OFF=KEYS, after reading the key set back through
                   the tree's tools/lakecache.sh
  overhead-before  HEAD cold, usage recorded (--usage), KEEP=false, no patch, no decision records, the release
                   before's toolchain
  overhead-head    the same with this head's toolchain
`run` runs the listed phases in order (`arm:KEYS`, `arm:` for all keys), first reading back every listed arm's key
set; every phase whose result is stored under its identity is skipped. Its `overhead-before` builds with
--before-toolchain beside `overhead-head`, as one pair, so that one Job runs both on one machine (the class picks each
Job's machine type): a pair whose `overhead-head` is not stored builds its `overhead-before` again.

The store: <store>/<run>/<base>-<head>/<toolchain sha256>/<patch id or none>/<targets digest>/<phase>/, the overhead
phases under <store>/<run>/<base>-<head>/overhead/<the pair's head toolchain sha256>/<targets digest>/<phase>/. The
store root's last component is the role. Each phase directory holds result.json (written last), and as the phase has
them decisions.jsonl, module-times.tsv, outputs.json (every package's modules), build.log, workspace.tar.zst and
records.tar.zst (base), records.tar.zst, heartbeats.json and hbreports.tar.zst (fresh), seconds.json, keys_off_readback
(arm). Sources, toolchains, the bundle and the patch are local paths, or gs:// or https:// URLs with #SHA256.

`report` reads stored phases (local directories) and writes report.json. `gate-run` reads one gate run's verdict lines
(usage-verdicts.jsonl from its buck2-gate-verdict artifact, or measure.py's {module: line} output), its what-ran JSONL
and the head's import headers, and writes its critical path and its compiled modules grouped by reason; with --compare,
it compares the verdicts with a harness arm's attempt records. A line whose closure cause is `closure-changed (part not
recorded by the gate)`, which the gate writes where it recorded no closure parts and Lake never writes, maps to no key;
with --closure-parts, Lake's decision records of the same run, it takes the key of the closure part that its module's
attempt there names. `causes-check` compares the cause table with a usageKeys.causes file. `agree` decides one module
with the step-1 replay's model over the run's stored base and fresh records, and compares that with the arm's verdict.
`forkhb` runs c-heartbeats' fork half (tests/elab files of a stage1 tree) and stores its values in --out, hbcheck's
FORK-DIR; `hbcheck` judges c-heartbeats over those values and a run's stored fresh phase together. `render-job` fills
script/usage-cutoff-chain-job.yaml.

Exit: 0; 1 when the control fails (a kept module differs from its fresh compile or is missing from a side), an
`uncovered` is not empty, a heartbeat row differs with no exception named, c-heartbeats' sign test fails, a kind of
read has no exact probe command, the fork half has no hbprobe.control.base row, a planted heartbeat control passes, a
forkhb compile after a test's first fails, or gate-run's comparison disagrees; 2 when a phase fails or cannot run, the
fork half of c-heartbeats names no fork commit and toolchain or another than the run's, or an input holds what the
harness does not know (a record version, kind, result, rule, cause, a restore result, a module with other than one
terminal record, a reason text, a duration, a probe row's name, a gate line with no closure part in --closure-parts);
3 when a figure reads UNKNOWN (such as a sign test over too few files, or coverage where the fork half has no probe)
and nothing else failed; causes-check exits 1 on any difference.
"""
import argparse
import concurrent.futures
import contextlib
import datetime
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shlex
import shutil
import statistics
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile

UNKNOWN = 'UNKNOWN'


class Refusal(Exception):
    """An input the harness does not know, or a phase that cannot run (exit 2)."""
    code = 2


class BuildFailed(Exception):
    """The phase's build exited non-zero; its result is stored as failed."""


def utc_now():
    return datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def stamp(text):
    print(f'{utc_now()} usage-cutoff-chain: {text}', file=sys.stderr, flush=True)


# ---------------------------------------------------------------------------------------------------------------------
# Decision records (LAKE_USAGE_DECISIONS; tests/lake/tests/usageDecideRecords/check.py)

KINDS = {'attempt', 'noVerdict', 'keepRejected', 'mode', 'terminal'}
RESULTS = {'traceReuse', 'inputHashRestore', 'archiveUnpack', 'serviceHit', 'indexRestore', 'kept', 'compiled',
           'compileFailed', 'otherFailure', 'blocked'}
RESTORES = {'inputHashRestore', 'archiveUnpack', 'serviceHit', 'indexRestore'}
_SITE_V1 = frozenset({'rule', 'check', 'module', 'artifact'})
_SITE_V3 = _SITE_V1 | {'extension', 'tree', 'stop', 'cause', 'useKind', 'declaration', 'construct'}
# The refusal-site fields of each record format the harness reads (Lake.DecisionRecord.formatVersion): 1 is
# linux-2693/usage-decide's, 2 the module-file port's, 3 DR-1's, 4 DR-2's, 5 the one whose read-tree site names its
# query and whose whole read names the key switched off. A record of a format not listed is refused; a later format's
# site fields are added here.
SITE_FIELDS = {1: _SITE_V1, 2: _SITE_V1, 3: _SITE_V3, 4: _SITE_V3 | {'recorders', 'tables'}}
SITE_FIELDS[5] = SITE_FIELDS[4] | {'query', 'key'}
# Sites before this format name no extension or cause: they are read by their reason text (REASON_TEXTS).
SITE_FORMAT = 3
# A gate verdict line of DR-1's format or later carries the writer's misses (the move adds them to Lake's attempt
# record), under this field.
WRITER_MISSES_FIELD = 'uncovered'


def name_text(value):
    """A name of the usage cutoff's protocol (a component array) as dotted text."""
    if value is None:
        return None
    if isinstance(value, list) and value and all(
            (isinstance(c, str) and c) or (isinstance(c, int) and not isinstance(c, bool)) for c in value):
        return '.'.join(str(c) for c in value)
    raise Refusal(f'{value!r} is not a name component array')


def check_record(r, where):
    if not isinstance(r, dict):
        raise Refusal(f'{where}: not a JSON object')
    version = r.get('version')
    if isinstance(version, bool) or version not in SITE_FIELDS:
        raise Refusal(f'{where}: a record of format version {version!r}, which the harness does not read')
    if r.get('kind') not in KINDS:
        raise Refusal(f'{where}: a record of unknown kind {r.get("kind")!r}')
    name_text(r.get('module'))
    if r['kind'] == 'terminal' and r.get('result') not in RESULTS:
        raise Refusal(f'{where}: unknown terminal result {r.get("result")!r}')
    if r['kind'] == 'attempt':
        if r.get('decision') not in ('keep', 'compile'):
            raise Refusal(f'{where}: unknown decision {r.get("decision")!r}')
        site = r.get('site')
        if site is not None and (not isinstance(site, dict) or not set(site) <= SITE_FIELDS[version]):
            raise Refusal(f'{where}: a site of format {version} with fields {sorted(site)}')


def parse_records(text, source='decision records'):
    records = []
    for i, line in enumerate(text.splitlines(), 1):
        if not line.strip():
            continue
        try:
            r = json.loads(line)
        except ValueError:
            raise Refusal(f'{source}:{i}: not JSON') from None
        check_record(r, f'{source}:{i}')
        records.append(r)
    return records


class PhaseRecords:
    """A phase's decision records read per module: exactly one terminal each, none a restore."""

    def __init__(self, records):
        by_module = {}
        for r in records:
            by_module.setdefault(name_text(r['module']), []).append(r)
        self.modules = set(by_module)
        self.compiled, self.kept, self.reused = set(), set(), set()
        self.reasons = {}
        self.attempts = 0
        self.verdict_ns = 0
        self.uncovered = {}
        for module, rs in sorted(by_module.items()):
            terminals = [r for r in rs if r['kind'] == 'terminal']
            if len(terminals) != 1:
                raise Refusal(f'{module} has {len(terminals)} terminal records, not exactly one')
            result = terminals[0]['result']
            if result in RESTORES:
                raise Refusal(f'{module} was restored ({result}): a cache answered a build that must compile')
            if self.uncovered != UNKNOWN:
                counts = terminals[0].get('uncovered')
                if counts is None:
                    self.uncovered = UNKNOWN
                elif not isinstance(counts, dict):
                    raise Refusal(f'{module}: uncovered {counts!r} is not an object')
                else:
                    for rule, n in counts.items():
                        self.uncovered[rule] = self.uncovered.get(rule, 0) + n
            attempts = [r for r in rs if r['kind'] == 'attempt']
            self.attempts += len(attempts)
            for a in attempts:
                ns = a.get('verdictNs')
                if self.verdict_ns != UNKNOWN:
                    self.verdict_ns = UNKNOWN if not isinstance(ns, int) else self.verdict_ns + ns
            reasons = [reason_of(a) for a in attempts if a['decision'] == 'compile']
            if result == 'kept':
                self.kept.add(module)
            elif result == 'traceReuse':
                self.reused.add(module)
            elif result in ('compiled', 'compileFailed') or any(a['decision'] == 'keep' for a in attempts):
                self.compiled.add(module)
                self.reasons[module] = (reasons[-1] if reasons
                                        else pseudo_reason('keepRejected' if attempts else 'noVerdict'))


def read_phase(text):
    return PhaseRecords(parse_records(text))


# ---------------------------------------------------------------------------------------------------------------------
# The cause table: each site rule, and the key that refines a compile at it (R3, R8)

KNOWN_KEYS = ('simp', 'grind', 'inst', 'extradecl', 'modnames', 'importers', 'nsconsts', 'bodies', 'tables',
              'closure-join')
SIMP_EXTENSIONS = ('Lean.Meta.simpExtension', 'Lean.Meta.sevalSimpExtension', 'Lean.Meta.Simp.simprocExtension',
                   'Lean.Meta.Simp.simprocSEvalExtension', 'Lean.Elab.WF.wfPreprocessSimpExtension',
                   'Lean.Elab.Tactic.Omega.bitvec_to_nat', 'Std.Internal.treeTacExt', 'Lean.methodSpecsSimpExtension',
                   'Lean.Meta.NormCast.pushCastExt')
GRIND_EXTENSIONS = ('Lean.Meta.Grind.grindExt', 'Lean.Meta.Grind.liaExt')
INSTANCE_EXTENSION = 'Lean.Meta.instanceExtension'
# The syntax kinds whose whole reads of the name map, a header or every constant each module-name key refines, as a
# site's `construct` names them (the innermost command or term elaborator running; each kind's components joined by
# dots): for modnames, Batteries' `open private … from M` (machcsl-riscv's pin 4453b52d); for importers, the kind Lean
# generates for machcsl-riscv's anonymous `path_inventory%` elab (Firmware/Ledger/PathInventory.lean); for nsconsts,
# machcsl-riscv's `eci_assemble`, whose `baseConsts` reads every constant (Linux/Model/Draft/ExecCtxInstMeta.lean).
MODNAMES_CONSTRUCTS = ('Lean.Elab.Command.openPrivate',)
IMPORTERS_CONSTRUCTS = ('Firmware.Draft.PathInventory.termPath_inventory%_[_,,]',)
NSCONSTS_CONSTRUCTS = ('LinuxMmu.SK.Draft.ExecCtxInst.eciAssemble',)
# L5: a change of the derived constants alone counts for `tables` only where each derived-constant lookup is recorded
# by name.
DERIVED_BY_NAME = False
# The whole-read causes under which a read maps by the extension, use kind or construct its site names (its key read
# whole: switched off by the caller, or in the release's default set); the other whole-read causes keep a read whole for
# a reason no key removes.
WHOLE_CAUSES = ('not-keyed', 'key-off', 'default-off')
OTHER_WHOLE_CAUSES = ('public-getter', 'default-instances', 'recorder-bound', 'library-callback', 'self-check-miss',
                      'outside-retrieval', 'module-file-pin')
# The causes of a read by key that name the part of its digest that changed: the entries its queries select, only the
# trie nodes their walks visit, or a module whose selected entries' digest is unvouched.
KEYED_CAUSES = ('tree-selection', 'tree-visited', 'tree-unvouched')
_REFUSE, _DERIVED = object(), object()
# rule -> (the site field it maps by, {value: key}): `extension` (an unlisted extension: no key), `useKind` and `cause`
# (an unlisted value exits 2), `construct` (MODNAMES_CONSTRUCTS and its siblings), `keyed`, or None (no key). A rule
# mapped by `cause` carries causes of its own; every other rule takes the whole-read causes alone. A `keyed` rule is a
# read by key: with no cause or a KEYED_CAUSES cause, what its queries select or visit changed, which no key removes;
# with `key-off` or `default-off`, its key read it whole, and it maps by its extension.
CAUSE_TABLE = {
    'read-states': ('extension', {**dict.fromkeys(SIMP_EXTENSIONS, 'simp'), **dict.fromkeys(GRIND_EXTENSIONS, 'grind')}),
    'read-instances': ('extension', {INSTANCE_EXTENSION: 'inst'}),
    'read-tree': ('keyed', {**dict.fromkeys(SIMP_EXTENSIONS, 'simp'), **dict.fromkeys(GRIND_EXTENSIONS, 'grind'),
                            INSTANCE_EXTENSION: 'inst'}),
    'extra-changed': ('useKind', {'declaration': 'extradecl', 'indirect': 'extradecl', 'machinery': None,
                                  'compiler-code': None, 'declarations': None, None: None}),
    'read-header': ('construct', None),
    'read-module-entries': ('construct', None),
    'read-all': ('construct', None),
    'resolved-changed': ('construct', None),
    'used-constant': ('cause', {None: None, 'used-statement': None, 'used-unfolding': None, 'used-body-read': 'bodies',
                                'used-body': 'bodies'}),
    'closure-changed': ('cause', {None: None, 'closure-order': None, 'closure-tables': 'tables',
                                  'closure-derived': _DERIVED, 'closure-both': None, 'closure-unrecorded': None,
                                  'uncomputed': _REFUSE}),
    **{rule: (None, None) for rule in (
        'binding', 'modsys', 'usage-record', 'ineligible', 'eager-unread', 'replay-unread', 'read-error',
        'kernel-duplicate', 'kernel-unread', 'no-current-record', 'left-closure', 'unknown-module', 'seal-breach',
        'noskip', 'sealed-reads', 'uncovered-closure', 'extra-unrecorded', 'closure-edge', 'sealed-reads-closure',
        'read-by-name', 'read-decl-entry', 'closure-order', 'read-scopes', 'spec-providers',
        'untrusted-closure-module', 'exported-names', 'flat-changed', 'no-exported-view')},
}
GROUP_FIELDS = ('rule', 'extension', 'provider', 'tree', 'cause', 'useKind', 'construct', 'tables', 'recorders', 'key')
# The gate gives a changed closure this cause where it recorded no closure parts, so `decide` could not compute the part
# (Lake's `uncomputed`). Lake never writes it: it is read in gate lines alone (GATE_CAUSES), outside the cause table.
GATE_CLOSURE = ('closure-changed', 'closure-changed (part not recorded by the gate)')
# (rule, cause) -> key of the causes only the gate writes
GATE_CAUSES = {GATE_CLOSURE: None}
# The closure-changed causes that name the part of a closure that changed: what --closure-parts reads from Lake's
# attempt for a GATE_CLOSURE line.
CLOSURE_PARTS = ('closure-order', 'closure-tables', 'closure-derived', 'closure-both')


def table_causes():
    causes = set(WHOLE_CAUSES) | set(OTHER_WHOLE_CAUSES) | set(KEYED_CAUSES)
    for how, rows in CAUSE_TABLE.values():
        if how == 'cause':
            causes |= set(rows) - {None}
    return causes


def construct_key(construct):
    if not construct:
        return None
    kinds = set(construct)
    for key, listed in (('modnames', MODNAMES_CONSTRUCTS), ('importers', IMPORTERS_CONSTRUCTS),
                        ('nsconsts', NSCONSTS_CONSTRUCTS)):
        if kinds <= set(listed):
            return key
    return None


def part_key(rule, cause, rows):
    """The key of a site of a rule mapped by `cause`; refuses a cause the table does not list for it."""
    if cause not in rows:
        raise Refusal(f'a {rule} site with cause {cause!r}, which the cause table does not list for it')
    key = rows[cause]
    if key is _REFUSE:
        raise Refusal(f'a {rule} site with cause {cause}: its parts cannot tell what changed')
    if key is _DERIVED:
        return 'tables' if DERIVED_BY_NAME else None
    return key


def site_key(reason):
    """The key the cause table maps a reason to, or None; refuses a rule or cause it does not list. A site that names
    the key it read whole (format 5's `key`, which Lake sets on a `key-off` or `default-off` read) maps by its part
    where that part alone maps to a key, else to the key it names."""
    rule, cause = reason['rule'], reason.get('cause')
    if rule not in CAUSE_TABLE:
        raise Refusal(f'site rule {rule!r} is not in the cause table')
    how, rows = CAUSE_TABLE[rule]
    named = reason.get('switched')
    if named is not None:
        if named not in KNOWN_KEYS:
            raise Refusal(f'a {rule} site names the key {named!r}, which the harness does not know')
        if how == 'cause' and cause not in ('key-off', 'default-off'):
            return part_key(rule, cause, rows) or named
        if cause in ('key-off', 'default-off'):
            return named
    if how == 'cause':
        return part_key(rule, cause, rows)
    if how == 'keyed':
        if cause not in (None, 'key-off', 'default-off') + KEYED_CAUSES:
            raise Refusal(f'a {rule} site with cause {cause!r}, which the cause table does not list for it')
        return rows.get(reason.get('extension')) if cause in ('key-off', 'default-off') else None
    if cause is not None and cause not in WHOLE_CAUSES:
        if cause in OTHER_WHOLE_CAUSES:
            return None
        raise Refusal(f'a {rule} site with cause {cause!r}, which the cause table does not list for it')
    if how == 'extension':
        return rows.get(reason.get('extension'))
    if how == 'useKind':
        if reason.get('useKind') not in rows:
            raise Refusal(f'an {rule} site with use kind {reason.get("useKind")!r}, which the cause table does not list')
        return rows[reason.get('useKind')]
    if how == 'construct':
        return construct_key(reason.get('construct'))
    return None


def pseudo_reason(rule):
    return {**dict.fromkeys(GROUP_FIELDS), 'declaration': None, 'stop': None, 'rule': rule}


def reason_of_site(site, version, keyer=site_key):
    reason = {'rule': site.get('rule'), 'extension': name_text(site.get('extension')),
              'provider': name_text(site.get('module')), 'declaration': name_text(site.get('declaration'))}
    for field in ('tree', 'stop', 'cause', 'useKind', 'tables', 'recorders'):
        reason[field] = site.get(field)
    reason['switched'] = site.get('key')
    if not isinstance(reason['rule'], str):
        raise Refusal(f'a site of format {version} without a rule')
    construct = site.get('construct')
    if construct is not None and not isinstance(construct, list):
        raise Refusal(f'a {reason["rule"]} site whose construct is not an array of kind names: {construct!r}')
    reason['construct'] = None if construct is None else tuple(name_text(kind) for kind in construct)
    reason['key'] = keyer(reason)
    return reason


def reason_of(record, keyer=site_key):
    """The reason of a compile attempt: its site from DR-1's format on, else (an earlier format, or no site) its reason
    text through REASON_TEXTS."""
    version, site = record['version'], record.get('site')
    if version >= SITE_FORMAT and isinstance(site, dict):
        return reason_of_site(site, version, keyer)
    text = record.get('reason')
    if not isinstance(text, str):
        raise Refusal(f'{name_text(record["module"])}: a compile attempt of format {version} without a reason text')
    reason = read_reason_text(text)
    if isinstance(site, dict) and site.get('rule') != reason['rule']:
        raise Refusal(f'the pinned table reads {text!r} as {reason["rule"]}, its site names {site.get("rule")!r}')
    return reason


# The fixed reason texts of linux-2693/usage-decide c4a55b6c (record formats 1 and 2, whose sites name no extension or
# cause), each with its rule and the site fields it names: `ext` the extension, `mm` the provider module.
REASON_TEXTS = [(re.compile(pattern), rule, fixed) for pattern, rule, fixed in (
    (r'it has no usage key', 'binding', {}),
    (r'its local inputs changed', 'binding', {}),
    (r'its usage record describes another \.olean', 'binding', {}),
    (r'a module-system file of its closure changed', 'modsys', {}),
    (r'its usage record is missing or is not the one its key was written from', 'usage-record', {}),
    (r'it is a module-system file, which the usage cutoff does not keep', 'ineligible', {}),
    (r'it is precompiled, which the usage cutoff does not keep', 'ineligible', {}),
    (r'(?P<mm>.+), whose provides changed, declares a kernel constant that (it declares itself|.+ declares)',
     'kernel-duplicate', {}),
    (r'(?P<mm>.+), of its closure, has no current usage record that gives its kernel constants', 'kernel-unread', {}),
    (r'the kernel constants of (?P<mm>.+), a module-system file of its closure, cannot be read', 'kernel-unread', {}),
    (r'the kernel constants of the toolchain modules it imports cannot be read', 'kernel-unread', {}),
    (r'(?P<mm>[^,]+), whose [^,]+, has no current usage record', 'no-current-record', {}),
    (r'(?P<mm>[^,]+), whose [^,]+, is no longer in its import closure', 'left-closure', {}),
    (r'(?P<mm>[^,]+), whose [^,]+, is neither in its import closure nor in the toolchain', 'unknown-module', {}),
    (r'(?P<mm>.+), of its closure, can read imported data past the seal \(.+ reaches .+ through '
     r'(`import all`|an import whose `import all` flag is unknown)\)', 'seal-breach', {}),
    (r'its import closure changed, or a direct import has no usage record that shows its closure, so a name it '
     r'looked up, used or referred to may resolve elsewhere', 'closure-changed', {}),
    (r'its usage record may be incomplete', 'noskip', {}),
    (r'its compile read imported data past the seal \(.+\)', 'sealed-reads', {}),
    (r'a module of its closure had no usage digests when it was compiled', 'uncovered-closure', {}),
    (r'its usage key does not record (?P<mm>.+), whose machinery it used', 'extra-unrecorded', {}),
    (r'(?P<mm>.+), whose machinery it used, changed', 'extra-changed', {}),
    (r"an import's closure changed after a module of its closure was compiled", 'closure-edge', {}),
    (r'a name it looked up, used or referred to may now resolve to another module', 'resolved-changed', {}),
    (r'(?P<mm>.+), of its closure, (has no current usage record, so nothing shows that it read no imported data past '
     r'the seal|read imported data past the seal \(.+\)|has a usage record that may miss a read, so nothing shows '
     r'that it read no imported data past the seal)', 'sealed-reads-closure', {}),
    (r'a declaration it read by name, .+, changed', 'read-by-name', {}),
    (r'the ordered header of (?P<mm>.+) that it read changed', 'read-header', {}),
    (r'the (?P<ext>\S+) entry of .+ that it read changed', 'read-decl-entry', {}),
    (r'the (?P<ext>\S+) entries of (?P<mm>.+) that it read changed', 'read-module-entries', {}),
    (r'the import order of (?P<mm>.+), whose imported data it read, is unavailable', 'closure-order', {}),
    (r'it read every imported declaration, and a module of its closure changed', 'read-all', {}),
    (r'the (?P<ext>\S+) entries of its closure changed', 'read-states', {}),
    (r'the (?P<ext>\S+) entries of namespace .+ in its closure changed', 'read-scopes', {}),
    (r'the instances of .+ in its closure changed', 'read-instances', {'extension': INSTANCE_EXTENSION}),
    (r'a constant it used, .+, changed meaning', 'used-constant', {}),
    (r'a specialization-cache key it looked up has other providers', 'spec-providers', {}),
    (r'(?P<mm>.+), of its closure, has no usage key that binds its records to its \.olean',
     'untrusted-closure-module', {}),
    (r'the eager read of its fact \S+ failed', 'eager-unread', {}),
    (r'the decision did not read its fact \S+', 'replay-unread', {}),
    (r'reading (its fact \S+|its facts) failed', 'read-error', {}),
)]


def read_reason_text(text):
    """The reason a pinned reason text gives (exactly one row of REASON_TEXTS must hold it)."""
    found = [(m, rule, fixed) for pattern, rule, fixed in REASON_TEXTS for m in [pattern.fullmatch(text)] if m]
    if len(found) != 1:
        held = 'does not hold' if not found else f'holds {len(found)} times'
        raise Refusal(f'the pinned reason-text table {held} {text!r}')
    m, rule, fixed = found[0]
    groups = m.groupdict()
    reason = {**pseudo_reason(rule), 'extension': groups.get('ext'), 'provider': groups.get('mm'), **fixed}
    reason['key'] = site_key(reason)
    return reason


# ---------------------------------------------------------------------------------------------------------------------
# Module times (src/lake/Lake/Build/ModuleTimes.lean) and the chain

MODULE_TIMES_HEADER = 'lake-module-times 3'
_ESCAPED = {'%', '.', ' ', '\t', '\n', '\r'}


def decode_component(s):
    if s == '%-':
        return ''
    if s.startswith('%#'):
        if re.fullmatch(r'0|[1-9][0-9]*', s[2:]):
            return s[2:]
        raise Refusal(f'bad name component {s!r}')
    if not s or ' ' in s or '\r' in s:
        raise Refusal(f'bad name component {s!r}')
    out, i = [], 0
    while i < len(s):
        if s[i] == '%':
            hexa = s[i + 1:i + 3]
            if not re.fullmatch(r'[0-9A-F]{2}', hexa) or chr(int(hexa, 16)) not in _ESCAPED:
                raise Refusal(f'bad name component {s!r}')
            out.append(chr(int(hexa, 16)))
            i += 3
        else:
            out.append(s[i])
            i += 1
    return ''.join(out)


def decode_module_name(encoded):
    if encoded == '%!':
        return '[anonymous]'
    return '.'.join(decode_component(c) for c in encoded.split('.'))


def read_module_times(text):
    """{module: (ms, [its imports])} of a module-times record."""
    lines = text.split('\n')
    if lines[0] != MODULE_TIMES_HEADER:
        raise Refusal(f'a module-times record that does not start with {MODULE_TIMES_HEADER!r}')
    rows = []
    for line in lines[1:]:
        if not line:
            continue
        fields = line.split('\t')
        if len(fields) != 4 or not fields[0].isdigit() or not all(i.isdigit() for i in fields[3].split()):
            raise Refusal(f'a bad module-times line {line!r}')
        rows.append((decode_module_name(fields[2]), int(fields[0]), [int(i) for i in fields[3].split()]))
    names = [name for name, _, _ in rows]
    out = {}
    for name, ms, imports in rows:
        if any(i >= len(names) for i in imports):
            raise Refusal(f'{name} imports a line the module-times record does not have')
        out[name] = (ms, [names[i] for i in imports])
    return out


def chain(imports, weights):
    """The longest import path over `imports` ({module: [imports]}) by `weights` (absent: 0): its seconds, and its
    modules of positive weight from the root up. Ties go to the first module by name."""
    order, state = [], {}
    for root in sorted(imports):
        if root in state:
            continue
        state[root] = 1
        stack = [(root, iter(sorted(imports[root])))]
        while stack:
            module, rest = stack[-1]
            for i in rest:
                if i not in imports:
                    continue
                if i not in state:
                    state[i] = 1
                    stack.append((i, iter(sorted(imports[i]))))
                    break
                if state[i] == 1:
                    raise Refusal(f'an import cycle through {i}')
            else:
                state[module] = 2
                order.append(module)
                stack.pop()
    best = {}
    for module in order:
        below = max((i for i in sorted(imports[module]) if i in imports), key=lambda i: best[i][0], default=None)
        best[module] = (weights.get(module, 0.0) + (best[below][0] if below else 0.0), below)
    if not best:
        return 0.0, []
    top = max(sorted(best), key=lambda m: best[m][0])
    path, module = [], top
    while module is not None:
        if weights.get(module, 0.0) > 0:
            path.append(module)
        module = best[module][1]
    return round(best[top][0], 6), path[::-1]


# ---------------------------------------------------------------------------------------------------------------------
# The seconds table (buck2-gate-what-ran JSONL)

LEAN_ROW = re.compile(r'\(lean (\S+)\)$')
DURATION = re.compile(r'(\d+(?::\d{2}){0,2}(?:\.\d+)?)s')


def parse_duration(text):
    """Buck2's `duration`: seconds, or M:SS.S, H:MM:SS.S, with an `s`."""
    m = DURATION.fullmatch(text) if isinstance(text, str) else None
    if not m:
        raise Refusal(f'a what-ran duration {text!r} of no known shape')
    fields = m.group(1).split(':')
    minutes = 0
    for f in fields[:-1]:
        minutes = minutes * 60 + int(f)
    return minutes * 60 + float(fields[-1])


def read_whatran(text):
    """The Lean compiles of a what-ran JSONL: {module: its longest duration that executed on the build service (`Re`)},
    and every module with a compile row, executed or not."""
    executed, modules = {}, set()
    for i, line in enumerate(text.splitlines(), 1):
        if not line.strip():
            continue
        try:
            row = json.loads(line)
        except ValueError:
            raise Refusal(f'what-ran line {i}: not JSON') from None
        m = LEAN_ROW.search(row.get('identity') or '')
        if not m:
            continue
        module, seconds = m.group(1), parse_duration(row.get('duration'))
        modules.add(module)
        if (row.get('reproducer') or {}).get('executor') == 'Re':
            executed[module] = max(executed.get(module, 0.0), round(seconds, 3))
    return executed, modules


# ---------------------------------------------------------------------------------------------------------------------
# Usage packs, stored records and heartbeats

USEPACK_MAGIC = 'lake-usepack'
# The `.usage` field holding the compile's keyed queries (`Lean.ModuleUsage.treeQueriesJsonInto`): per trie of an
# extension read by key, `[extension, trie, strict, unify, buckets]`
KEYED_QUERIES_FIELD = 'treeQueries'


def read_usepack(data):
    """{'k', 'u', 'v'} of a `.usepack` (src/lake/Lake/Build/UsagePack.lean): each part's bytes, or None."""
    header, _, rest = data.partition(b'\n')
    words = header.decode('ascii', 'replace').split()
    if words[:2] != [USEPACK_MAGIC, '1'] or [w[:2] for w in words[2:]] != ['k=', 'u=', 'v=']:
        raise Refusal(f'not a version-1 usage pack: {header[:80]!r}')
    parts, offset = {}, 0
    for word in words[2:]:
        name, value = word.split('=', 1)
        if value == '-':
            parts[name] = None
            continue
        size = value.split(':', 1)[0]
        if not size.isdigit():
            raise Refusal(f'a usage pack part of no size: {word!r}')
        parts[name] = rest[offset:offset + int(size)]
        offset += int(size)
    if offset != len(rest):
        raise Refusal('a usage pack whose size is not the one its header records')
    return parts


def keyed_queries(usage):
    """The keyed retrievals a `.usage` record holds: its strict and unification queries and its root buckets read."""
    trees = (usage.get(KEYED_QUERIES_FIELD) or {}).get('trees') or []
    return sum(len(tree[2]) + len(tree[3]) + len(tree[4]) for tree in trees)


def heartbeat_selection(lib, value):
    """The modules of --heartbeats and the rest of their ranking: the N with the most keyed queries in their `.usage`
    (packed in `.usepack` files under the build's lib directory) and the others in that order, or the listed ones and
    no others."""
    lib = Path(lib)
    packs = {'.'.join(p.relative_to(lib).with_suffix('').parts): p for p in lib.rglob('*.usepack')}
    if value.isdigit():
        counts = {}
        for module, path in packs.items():
            usage = read_usepack(path.read_bytes())['u']
            counts[module] = keyed_queries(json.loads(usage)) if usage else 0
        ranking = sorted(counts, key=lambda m: (-counts[m], m))
        return ranking[:int(value)], ranking[int(value):]
    modules = [m for m in value.split(',') if m]
    missing = [m for m in modules if m not in packs]
    if missing:
        raise Refusal(f'--heartbeats names modules with no usage pack in the build: {", ".join(missing)}')
    return modules, []


HBREPORT_HEADER = re.compile(r'# heartbeat-report v1 module=.* thrown=(\d+) kernel_thrown=(\d+)')


def read_hbreport(text):
    """The thrown counts and the rows (position, command, [used, budget, thrown]) of a `.hbreport`
    (src/Lean/Elab/Frontend.lean, `writeHeartbeatReport`)."""
    lines = text.splitlines()
    m = HBREPORT_HEADER.fullmatch(lines[0]) if lines else None
    if not m:
        raise Refusal('not a heartbeat report (v1)')
    rows = []
    for line in lines[1:]:
        fields = line.split('\t')
        if len(fields) != 5 or not all(f.isdigit() for f in fields[2:]):
            raise Refusal(f'a bad heartbeat report row {line!r}')
        rows.append((fields[0], fields[1], [int(f) for f in fields[2:]]))
    return [int(m.group(1)), int(m.group(2))], rows


# c-heartbeats. The format of its stored values, which is part of a heartbeat phase's identity:
HB_FORMAT = 'hb4'
# The sign test needs this many files (tests or modules) whose median d is not 0, and fails below this p.
HB_MIN_NONZERO = 10
HB_ALPHA = 0.001
# Compiles a side: six for a module with a command whose values differ; twelve for an exact command whose two values
# differ (it fails only if each side stays one value through them) or a noisy command past its bound; twenty-four for
# a noisy command still past it.
HB_COMPILES = (6, 12, 24)
# hbcheck reports how many files' median shift is above this share of their median value without recording.
HB_SHARE_MARK = 0.001
# The N form adds this many modules of its ranking at a time while it and the fork half (`--fork-hb`) have fewer than
# HB_TARGET_NONZERO files whose median d is not 0, up to --heartbeats-cap modules; then, still short, it compiles each
# module with a noisy command HB_EXTEND more times a side.
HB_ADD_MODULES = 50
HB_TARGET_NONZERO = 80
HB_MAX_MODULES = 1000
HB_EXTEND = 6
HB_KINDS = ('simp', 'grind', 'inst', 'body')
# The row of the checks at positions outside every command, which a report writes only where it has one
HB_OUTSIDE = '<outside>'
# A compile's two sides differ in recording alone: their directories' names have one length, and a compile without
# recording ends its command line with its package root again, padded with slashes to the length of `--usage=PATH`. An
# option Lean ignores would not do: setting even an unknown `weak.` option allocates one counted object outside every
# command.
HB_SIDE_DIRS = {'without': 'of', 'with': 'on'}


def hb_usage_option(usage, recording, root):
    """The last argument of a compile whose `.usage` path is `usage` and whose package root is `root`: `--usage=USAGE`
    with recording, else `--root=ROOT` padded with slashes to its length."""
    option, pad = f'--usage={usage}', f'--root={root}'
    if len(option) < len(pad):
        raise Refusal(f'{option} is shorter than {pad}')
    return option if recording else pad + '/' * (len(option) - len(pad))


KEBAB = re.compile(r'[a-z0-9]+(-[a-z0-9]+)*')


def name_components(name):
    """A Lean name's components as a report's name column writes it: split at the dots outside «», the guillemets
    stripped."""
    parts, quoted = [''], False
    for c in name:
        if c in '«»':
            quoted = c == '«'
        elif c == '.' and not quoted:
            parts.append('')
        else:
            parts[-1] += c
    return parts


def probe_of(command):
    """(label, is_control) of a row of tests/elab/heartbeatReportProbe.lean by its name: `hbprobe.kind.<kind>` (a probe
    per kind of read), `hbprobe.site.<site rule>[.<lookup>]` (a probe per recorded read site), `hbprobe.control.<the
    full name of the probe it twins>` or `hbprobe.control.base` (LINUX-2693's control); None for any other row. The
    label is the probe's name after `hbprobe.` (a control's, its twin's), its components unquoted."""
    parts = name_components(command)
    if parts[0] != 'hbprobe':
        return None
    control = parts[1:2] == ['control']
    label = parts[1:]
    if control:
        label = ['base'] if parts[2:] == ['base'] else parts[3:] if parts[2:3] == ['hbprobe'] else []
    if not ((label[:1] == ['kind'] and len(label) == 2 and label[1] in HB_KINDS)
            or (label[:1] == ['site'] and len(label) in (2, 3) and KEBAB.fullmatch(label[1]) and all(label[2:]))
            or (control and label == ['base'] and parts[2:] == ['base'])):
        raise Refusal(f'{command!r} is not a probe row the harness reads: hbprobe.kind.<{"|".join(HB_KINDS)}>, '
                      'hbprobe.site.<site-rule>[.<lookup>], hbprobe.control.<the probe\'s name> or '
                      'hbprobe.control.base')
    return '.'.join(label), control


def hb_control(command):
    probe = probe_of(command)
    return probe is not None and probe[1]


def hb_record(module, without, with_usage, body_reads):
    """One module's heartbeat values from its reports, one or more a side and as many each: `commands`, each row every
    report has (or `<outside>`, which reads 0 where a report has none) with the same budget and thrown count, and its
    used heartbeats in each compile a side; `differ`, each other row, and the header where its thrown counts differ,
    with each report's [used, budget, thrown] (None where it has no such row) and why; `body_reads`, whether its first
    compile with recording wrote a non-empty `.bodyreads`. Rows are matched by position and command."""
    if len(without) != len(with_usage):
        raise Refusal(f'{module}: {len(without)} reports without recording and {len(with_usage)} with it, not as many '
                      'reports a side')
    sides = {'without': [read_hbreport(t) for t in without], 'with': [read_hbreport(t) for t in with_usage]}
    record = {'module': module, 'compiles': len(without), 'body_reads': body_reads, 'differ': [], 'commands': []}
    headers = {side: [header for header, _ in reports] for side, reports in sides.items()}
    if len({tuple(h) for hs in headers.values() for h in hs}) > 1:
        record['differ'].append({'module': module, 'position': '-', 'command': '<header>', **headers,
                                 'why': 'the thrown counts are not the same in every report'})
    tables = {side: [{(p, c): values for p, c, values in rows} for _, rows in reports]
              for side, reports in sides.items()}
    for position, command in dict.fromkeys(key for side in tables.values() for table in side for key in table):
        at = {side: [table.get((position, command)) for table in side_tables] for side, side_tables in tables.items()}
        present = [values for side in at.values() for values in side if values is not None]
        row = {'module': module, 'position': position, 'command': command}
        if len(present) < 2 * len(without) and command != HB_OUTSIDE:
            why = 'not every report has this row'
        elif len({tuple(values[1:]) for values in present}) > 1:
            why = 'its budget or thrown count is not the same in every report'
        else:
            record['commands'].append({**row, **{side: [values[0] if values else 0 for values in side_values]
                                                 for side, side_values in at.items()}})
            continue
        record['differ'].append({**row, **at, 'why': why})
    return record


def hbschedule(record):
    """c-heartbeats' schedule of compiles for one module: the compiles a side to add to its record, 0 once it is
    complete. A module with a row whose values are not all one (or one its reports disagree on) gets six compiles a side
    in all; one with a command that hb_split cannot judge yet or finds past its bound, twelve; one with a command still
    past its bound, twenty-four. A control row, one heartbeat more with recording by design, counts for none."""
    six, twelve, most = HB_COMPILES
    compiles = record['compiles']
    commands = [c for c in record['commands'] if not hb_control(c['command'])]
    if compiles < six:
        varies = record['differ'] or any(len(set(c['without'] + c['with'])) > 1 for c in commands)
        return six - compiles if varies else 0
    verdicts = [hb_split(c['without'], c['with']) for c in commands]
    past = any(v['verdict'] == 'fail' and 'd' in v for v in verdicts)
    if compiles < twelve and (past or any(v['verdict'] == UNKNOWN for v in verdicts)):
        return twelve - compiles
    return most - compiles if past and compiles < most else 0


def hb_split(without, with_usage):
    """c-heartbeats' split of a command by its used heartbeats in each compile without and with recording, the one
    place the rule tells `exact` from noisy: `exact` where each side is one value and the two are equal; where each side
    is one value and the two differ, `fail` once each side has HB_COMPILES[1] compiles and UNKNOWN before; else noisy,
    with d, the median with recording minus the median without, and its bound, the larger of twice the spread without
    and 1, and `noisy` where |d| is at most the bound, else `fail`. A `fail` or an UNKNOWN gives `why`."""
    if len(set(without)) == 1 and len(set(with_usage)) == 1:
        if without[0] == with_usage[0]:
            return {'verdict': 'exact'}
        if min(len(without), len(with_usage)) < HB_COMPILES[1]:
            return {'verdict': UNKNOWN, 'why': f'each side is one value and the two differ, in fewer than '
                                               f'{HB_COMPILES[1]} compiles a side'}
        return {'verdict': 'fail', 'why': f'each side is one value through {len(without)} compiles and the two differ'}
    d = statistics.median(with_usage) - statistics.median(without)
    # the floor of 1: a median of an even count averages two values, so a one-heartbeat flip can move it by a half
    bound = max(2 * (max(without) - min(without)), 1)
    if abs(d) <= bound:
        return {'verdict': 'noisy', 'd': d, 'bound': bound}
    return {'verdict': 'fail', 'd': d, 'bound': bound, 'why': 'its d is past its bound'}


def hbcompare(command, without, with_usage, complete=True):
    """c-heartbeats' verdict on one command from its used heartbeats in each compile without and with recording; UNKNOWN
    where its module's schedule (hbschedule) is not complete. A control row (probe_of) is `control` where its values
    without are all equal and each one with is that value plus 1; a probe is `exact` where hb_split finds it exact; any
    other command is hb_split's verdict. Anything else is `fail`, with `why`."""
    if not complete:
        return {'verdict': UNKNOWN}
    probe = probe_of(command)
    if probe and probe[1]:
        values = set(without)
        if len(values) == 1 and set(with_usage) == {v + 1 for v in values}:
            return {'verdict': 'control'}
        return {'verdict': 'fail',
                'why': 'a control row is not one value without recording and that value plus 1 with it'}
    split = hb_split(without, with_usage)
    if probe and split['verdict'] != 'exact':
        return {'verdict': 'fail', 'why': 'a probe that is not exact'}
    return split


def sign_figures(ds):
    """Of the n values of `ds` that are not 0, k are above 0; p is the chance of k or more of n with no effect of
    recording (Binomial(n, 1/2))."""
    n = sum(1 for d in ds if d != 0)
    k = sum(1 for d in ds if d > 0)
    return {'n': n, 'k': k, 'p': sum(math.comb(n, i) for i in range(k, n + 1)) / 2 ** n}


def rows_by_file(noisy):
    """{file (a record's module): its noisy commands}."""
    by_file = {}
    for row in noisy:
        by_file.setdefault(row['module'], []).append(row)
    return by_file


def hb_sign_test(noisy):
    """c-heartbeats' one-sided sign test over files, a fork test file or a harness module each: the sign figures
    (sign_figures) of each file's median d over its noisy commands. It fails where p is below HB_ALPHA and reads UNKNOWN
    where n is below HB_MIN_NONZERO."""
    medians = [statistics.median(row['d'] for row in rows) for rows in rows_by_file(noisy).values()]
    figures = sign_figures(medians)
    result = UNKNOWN if figures['n'] < HB_MIN_NONZERO else 'fail' if figures['p'] < HB_ALPHA else 'pass'
    return {'noisy': len(noisy), 'files': len(medians), **figures, 'result': result}


def distribution(values):
    """The quartiles (25%, 50% and 75%, interpolated between the sorted values) and the largest of `values`; None
    where there are none."""
    if not values:
        return {'quartiles': None, 'max': None}
    # statistics.quantiles takes one value only from Python 3.13
    quartiles = statistics.quantiles(values, n=4, method='inclusive') if len(values) > 1 else list(values) * 3
    return {'quartiles': quartiles, 'max': max(values)}


def hb_file_shifts(noisy):
    """Each file's shift, which the sign test counts: `d`, the median d of its noisy commands, `median_off`, the median
    of their medians without recording, and `share`, d / median_off (None where median_off is 0); with the
    distribution of the files' d and of their shares, and how many shares are above HB_SHARE_MARK."""
    files = []
    for module, rows in rows_by_file(noisy).items():
        d = statistics.median(row['d'] for row in rows)
        off = statistics.median(statistics.median(row['without']) for row in rows)
        files.append({'module': module, 'd': d, 'median_off': off, 'share': d / off if off else None})
    shares = [f['share'] for f in files if f['share'] is not None]
    above = sum(1 for share in shares if share > HB_SHARE_MARK)
    return {'files': files, 'd': distribution([f['d'] for f in files]), 'share': distribution(shares),
            'above_mark': {'mark': HB_SHARE_MARK, 'files': above, 'of': len(shares),
                           'share': above / len(shares) if shares else None}}


def hb_figures(noisy):
    """Figures hbcheck reports beside its verdict and judges nothing by: `commands`, the sign figures over the noisy
    commands' d; `agreement`, over the pairs of noisy commands with d not 0 in one file, the share whose d have one
    sign, beside q^2 + (1 - q)^2, the share were shifts independent (q the share above 0 of all noisy commands with d
    not 0); `bound_failures`, each noisy command past its bound with its median and spread without recording, by that
    median."""
    pairs = same = 0
    for ds in ([row['d'] for row in rows] for rows in rows_by_file(noisy).values()):
        above, below = sum(1 for d in ds if d > 0), sum(1 for d in ds if d < 0)
        pairs += math.comb(above + below, 2)
        same += math.comb(above, 2) + math.comb(below, 2)
    commands = sign_figures([row['d'] for row in noisy])
    q = commands['k'] / commands['n'] if commands['n'] else None
    failures = [{'module': row['module'], 'position': row['position'], 'command': row['command'], 'd': row['d'],
                 'bound': row['bound'], 'median_off': statistics.median(row['without']),
                 'spread_off': max(row['without']) - min(row['without'])}
                for row in noisy if row['verdict'] == 'fail']
    return {'commands': {'noisy': len(noisy), **commands},
            'agreement': {'pairs': pairs, 'same_sign': same, 'share': same / pairs if pairs else None,
                          'expected': None if q is None else q * q + (1 - q) ** 2},
            'bound_failures': sorted(failures, key=lambda row: row['median_off'])}


def hb_verdicts(record):
    """Each command of a module record with its hbcompare verdict."""
    complete = hbschedule(record) == 0
    return [(c, hbcompare(c['command'], c['without'], c['with'], complete)) for c in record['commands']]


# The planted commands' X: the largest value of an exact command where it is at least this, so that 0.5% of X rounded
# down is at least 2 heartbeats, else this; and the compiles a side the X/X+1 plant is judged at.
HB_PLANT_X = 400
HB_PLANT_COMPILES = (6, 12, 18, 24, 30)
HB_PLANT = '<planted>'


def hb_planted(without, with_usage, command=HB_PLANT):
    """A planted command's hbcompare verdict, `caught` where it fails."""
    verdict = hbcompare(command, without, with_usage)
    return {**verdict, 'result': 'caught' if verdict['verdict'] == 'fail' else 'not caught'}


def hb_plants(noisy, exact):
    """c-heartbeats' planted controls, each of which the rule must catch (`caught`; `not caught` where it does not,
    UNKNOWN where it cannot run), each judged on its values as final, with no compiles added: `bound`, the first noisy
    command with its values with recording shifted to one heartbeat past its bound; `five_of_six`, a command of X in
    each of six compiles without recording and X + k in five of six with it, for k 2 and 0.5% of X rounded down, X the
    largest value of an exact command (`exact`) where it is at least HB_PLANT_X, else HB_PLANT_X; `two_values`, a
    command of X in five of each six compiles without recording and X + 1 in one, and X + 3 in five with it and X + 4 in
    one, at each count of HB_PLANT_COMPILES; `sign_test`, every noisy command with its values with recording shifted up
    by its spread without recording, or by 1 where that is 0, judged by the sign test."""
    plants = {'bound': {'result': UNKNOWN}}
    if noisy:
        first = noisy[0]
        shift = first['bound'] + 1 - first['d']
        plants['bound'] = {'module': first['module'], 'position': first['position'], 'command': first['command'],
                           'shift': shift,
                           **hb_planted(first['without'], [v + shift for v in first['with']], first['command'])}
    top = max(exact, key=lambda row: row['without'][0], default=None)
    if top is not None and top['without'][0] >= HB_PLANT_X:
        named = {'module': top['module'], 'command': top['command'], 'x': top['without'][0]}
    else:
        named = {'module': None, 'command': None, 'x': HB_PLANT_X}
    x, six = named['x'], HB_COMPILES[0]
    five = [{'k': k, **hb_planted([x] * six, [x + k] * (six - 1) + [x])} for k in (2, x // 200)]
    off, on = [x] * (six - 1) + [x + 1], [x + 3] * (six - 1) + [x + 4]
    two = [{'compiles': n, **hb_planted(off * (n // six), on * (n // six))} for n in HB_PLANT_COMPILES]
    for name, cases in (('five_of_six', five), ('two_values', two)):
        caught = all(case['result'] == 'caught' for case in cases)
        plants[name] = {**named, 'cases': cases, 'result': 'caught' if caught else 'not caught'}
    shifted = []
    for row in noisy:
        spread = max(row['without']) - min(row['without']) or 1
        shifted.append({**row, **hbcompare(row['command'], row['without'], [v + spread for v in row['with']])})
    test = hb_sign_test(shifted)
    plants['sign_test'] = {**test, 'bound_passes': sum(1 for row in shifted if row['verdict'] == 'noisy'),
                           'result': {'fail': 'caught', 'pass': 'not caught'}.get(test['result'], UNKNOWN)}
    return plants


def heartbeat_exceptions(exceptions):
    """{(module, command): exception} of an --exceptions file's `heartbeats` entries."""
    named = {}
    for entry in exceptions.get('heartbeats', ()):
        if not isinstance(entry, dict) or not all(isinstance(entry.get(k), str)
                                                  for k in ('module', 'command', 'exception')):
            raise Refusal(f'an --exceptions heartbeats entry is not module, command and exception strings: {entry!r}')
        named[(entry['module'], entry['command'])] = entry['exception']
    return named


# What `report` judges of a run's heartbeats; the probe commands are the fork half's.
HB_REPORT_SCOPE = ("this run's commands alone, its sign test and planted controls given and not judged and no probe "
                   "coverage; c-heartbeats is `hbcheck` over the fork half's values and this fresh phase together")


def hb_check(fork, run, named):
    """c-heartbeats over the records of the fork half (`fork`; None where a run is judged alone, as `report` judges it)
    and of a run (`run`) taken together: each command's hbcompare verdict; the rows that differ (the records' own, each
    failing command and each kind or site probe without its control), each with the heartbeat exception `named` gives
    it by (module, command); the sign test over files (hb_sign_test) with the files' shifts (hb_file_shifts); the
    planted controls; and, with a fork half, its `hbprobe.control.base` row and the exact `hbprobe.kind.<kind>` command
    that no exception names that covers each kind of read (UNKNOWN where the fork half has no kind or site probe; `body`
    only where a record of either half holds a body read). With the `failures` and the `unknown` figures it reads."""
    records = (fork or []) + run
    differ, incomplete, noisy, controls, exact = [], [], [], [], []
    covering = dict.fromkeys(HB_KINDS)
    for record in records:
        differ += record['differ']
        labels = {probe_of(c['command']) for c in record['commands']}
        for command, verdict in hb_verdicts(record):
            row = {**command, **verdict}
            probe = probe_of(command['command'])
            if probe and probe[1]:
                controls.append(row)
            elif 'd' in verdict:
                noisy.append(row)
            elif verdict['verdict'] == 'exact':
                exact.append(row)
            if verdict['verdict'] == UNKNOWN:
                incomplete.append(row)
            elif verdict['verdict'] == 'fail':
                differ.append(row)
            if probe and not probe[1]:
                if (probe[0], True) not in labels:
                    differ.append({**row, 'why': f'no hbprobe.control.{probe[0]} row'})
                kind = probe[0][len('kind.'):] if probe[0].startswith('kind.') else None
                excepted = (record['module'], command['command']) in named
                if kind and verdict['verdict'] == 'exact' and not excepted and covering[kind] is None:
                    covering[kind] = f'{record["module"]} {command["command"]}'
    differ = [{**row, 'exception': named.get((row['module'], row['command']))} for row in differ]
    sign_test, plants = {**hb_sign_test(noisy), 'shifts': hb_file_shifts(noisy)}, hb_plants(noisy, exact)
    compared = sum(len(r['commands']) for r in records) - len(controls)
    check = {'compared_modules': len(records), 'compared_commands': compared, 'differ': differ,
             'unknown_commands': incomplete, 'noisy': noisy, 'controls': controls, 'sign_test': sign_test,
             'plants': plants, 'figures': hb_figures(noisy)}
    failures, unknown = [], []
    unnamed = [f'{r["module"]} {r["command"]}' for r in differ if r['exception'] is None]
    if unnamed:
        failures.append(f'heartbeat rows differ with no exception named: {unnamed}')
    if incomplete:
        unknown.append(f'{len(incomplete)} commands of modules whose schedule is not complete: '
                       f'{sorted({r["module"] for r in incomplete})}')
    # The sign test and the planted controls are figures of the check across both halves (hbcheck); a run judged alone
    # (fork None, as `report` judges it) gives them unjudged.
    if fork is not None and sign_test['result'] == UNKNOWN:
        unknown.append(f'fewer than {HB_MIN_NONZERO} files have a median d not 0 ({sign_test["n"]} of '
                       f'{sign_test["files"]}): the sign test needs more modules or compiles')
    elif fork is not None and sign_test['result'] == 'fail':
        failures.append(f'the sign test fails: {sign_test["k"]} of {sign_test["n"]} files with a median d not 0 have '
                        f'it above 0, p {sign_test["p"]:.3g} < {HB_ALPHA}')
    if fork is not None:
        probes = {probe_of(c['command']) for r in fork for c in r['commands']} - {None}
        if ('base', True) not in probes:
            failures.append('the fork half has no hbprobe.control.base row')
        if all(control for _, control in probes):
            check['coverage'] = UNKNOWN
            unknown.append('the fork half has no hbprobe.kind or hbprobe.site row, so its coverage is UNKNOWN')
        else:
            if not any(r['body_reads'] for r in records):
                covering['body'] = 'not recorded'
            check['coverage'] = covering
            failures += [f'no exact hbprobe.kind.{kind} command' for kind, row in covering.items() if row is None]
    if fork is not None and plants['bound']['result'] == 'not caught':
        failures.append(f'the planted shift of {plants["bound"]["module"]} {plants["bound"]["command"]} to one '
                        'heartbeat past its bound passes hbcompare')
    elif fork is not None and plants['bound']['result'] == UNKNOWN:
        unknown.append('no noisy command to plant a shift past its bound in')
    five, two = plants['five_of_six'], plants['two_values']
    missed_k = [str(case['k']) for case in five['cases'] if case['result'] == 'not caught']
    missed_at = [str(case['compiles']) for case in two['cases'] if case['result'] == 'not caught']
    if fork is not None and missed_k:
        failures.append(f'the planted command of {five["x"]} without recording and {five["x"]} + k in five of six '
                        f'compiles with it passes hbcompare for k {", ".join(missed_k)}')
    if fork is not None and missed_at:
        failures.append(f'the planted command of {two["x"]} and {two["x"]} + 1 without recording and {two["x"]} + 3 '
                        f'and {two["x"]} + 4 with it passes hbcompare at {", ".join(missed_at)} compiles')
    if fork is not None and plants['sign_test']['result'] == 'not caught':
        failures.append(f'the planted shift of each noisy command by its spread (1 where it is 0) passes the sign '
                        f'test: {plants["sign_test"]["k"]} of {plants["sign_test"]["n"]}, '
                        f'p {plants["sign_test"]["p"]:.3g}')
    elif fork is not None and plants['sign_test']['result'] == UNKNOWN:
        unknown.append(f'the planted shift by spread has fewer than {HB_MIN_NONZERO} files with a median d not 0')
    check.update(failures=failures, unknown=unknown)
    return check


def hb_unequal(records, controls=True):
    """The rows of `records` that recording changes: each row their reports disagree on, and each command, a control
    row among them unless `controls` is false, that hb_split fails or cannot judge, or whose module's schedule is not
    complete."""
    rows = []
    for record in records:
        rows += record['differ']
        complete = hbschedule(record) == 0
        for command in record['commands']:
            if not controls and hb_control(command['command']):
                continue
            verdict = hb_split(command['without'], command['with']) if complete else {'verdict': UNKNOWN}
            if verdict['verdict'] in ('fail', UNKNOWN):
                rows.append({**command, **verdict})
    return rows


def hb_forced(forced):
    """c-heartbeats' forced reservation failure (forkhb --forced-reservation-failure): its `built` compiles, recording
    on with the recorder heap's reservation forced to fail, must equal recording off in every row (hb_unequal finds
    none), each compile's usage record naming the failed reservation (`recorder_heap_failure` HB_RESERVATION_FAILURE).
    Its `fallback` compiles, the same failure with recording kept on the compile's heap as before the recorder heap,
    are reported and judge nothing (the compile-heap plant, hb_heap_plant, is the case recording on the compile's heap
    must fail): the rows other than a control that fail the comparison, and each control's median shift (the fallback
    leaves the controls recording, so one heartbeat more by design). The control's figures and its failures."""
    if forced is None or 'built' not in forced:
        return {'result': UNKNOWN}, ['the forced reservation failure did not run (forkhb --forced-reservation-failure)']
    built, fallback = hb_unequal(forced['built']), hb_unequal(forced['fallback'], controls=False)
    unnamed = [f'{r["module"]} compile {i + 1}' for r in forced['built']
               for i, failure in enumerate(r['recorder_heap_failure']) if failure != HB_RESERVATION_FAILURE]
    failures = []
    if built:
        rows = [f'{r["module"]} {r["command"]}' for r in built]
        failures.append(f'with the reservation forced to fail, recording changes {rows}')
    if unnamed:
        failures.append(f'with the reservation forced to fail, a usage record does not name it: {unnamed}')
    controls = [statistics.median(c['with']) - statistics.median(c['without'])
                for r in forced['fallback'] for c in r['commands'] if hb_control(c['command'])]
    figures = {'modules': [r['module'] for r in forced['built']], 'built_unequal': built, 'unnamed': unnamed,
               'fallback_unequal': fallback, 'fallback_control_shifts': controls,
               'result': 'fail' if failures else 'pass'}
    return figures, failures


def hb_heap_plant(forced):
    """c-heartbeats' compile-heap plant (forkhb --compile-heap-plant): with the recorders allocating on the compile's
    heap and keeping its objects, recording must change a row other than a control (hb_unequal). Its figures, its
    failures and what it could not judge."""
    records = (forced or {}).get('compile_heap')
    if records is None:
        return {'result': UNKNOWN}, [], ['the compile-heap plant did not run (forkhb --compile-heap-plant)']
    caught = hb_unequal(records, controls=False)
    figures = {'modules': [r['module'] for r in records], 'unequal': caught,
               'result': 'caught' if caught else 'not caught'}
    failures = [] if caught else \
        ['with the recorders on the compile\'s heap, recording changes no row but the controls']
    return figures, failures, []


def hb_pre_fix(forced):
    """c-heartbeats' pre-fix recorder arm (forkhb --pre-fix-recorder): the reservation forced to fail with recording
    kept on the compile's heap and the recorders allocating there and keeping its objects (HB_FORCED_ENV's `pre_fix`),
    where recording must change a row other than a control (hb_unequal). Its figures, its failures and what it could not
    judge."""
    records = (forced or {}).get('pre_fix')
    if records is None:
        return {'result': UNKNOWN}, [], ['the pre-fix recorder did not run (forkhb --pre-fix-recorder)']
    caught = hb_unequal(records, controls=False)
    figures = {'modules': [r['module'] for r in records], 'unequal': caught,
               'result': 'caught' if caught else 'not caught'}
    failures = [] if caught else \
        ['with the reservation forced to fail and the pre-fix recorder, recording changes no row but the controls']
    return figures, failures, []


def heartbeat_compile(tree, module, source, olean, env, usage):
    """One compile of `module` alone against the imports the build made, with recording into `usage` or, where it is
    None, without (hb_usage_option); Lean writes its `.hbreport` beside `olean`."""
    # Elaboration on other threads makes a command's heartbeats differ between compiles.
    argv = ['lake', '--no-build', 'lean', str(source), '--', '-DElab.async=false', '-o', str(olean),
            hb_usage_option(olean.with_suffix('.usage'), usage is not None, '.')]
    proc = subprocess.run(argv, cwd=tree, env=env, capture_output=True, text=True)
    if proc.returncode:
        stamp(f'{module}: {" ".join(argv)} exited {proc.returncode}: {proc.stderr[-2000:]}')
    return proc.returncode


def nonempty_file(path):
    return path.is_file() and path.stat().st_size > 0


def hb_nonzero(records):
    """The records (files) whose median d over their noisy commands is not 0."""
    count = 0
    for record in records:
        ds = [verdict['d'] for _, verdict in hb_verdicts(record) if 'd' in verdict]
        count += bool(ds) and statistics.median(ds) != 0
    return count


def run_heartbeats(tree, value, env, scratch, out, half, max_modules, fork):
    """c-heartbeats' harness half: the --heartbeats modules, each compiled alone on hbschedule's schedule; then, while
    they and the fork half's records (`fork`, of --fork-hb) have fewer than HB_TARGET_NONZERO files whose median d is
    not 0, the next HB_ADD_MODULES modules of the ranking, up to `max_modules` modules; and where that stops short,
    HB_EXTEND more compiles a side of each module with a noisy command, then its schedule again. Writes every compile's
    `.hbreport` (hbreports.tar.zst) and heartbeats.json: `half` (its fork commit and toolchain), each module's record
    (hb_record), the modules added and those compiled more."""
    modules, rest = heartbeat_selection(tree / '.lake/build/lib/lean', value)
    hb_env = {k: v for k, v in env.items() if k != 'LAKE_USAGE_DECISIONS'}
    hb_env.update(LEAN_HEARTBEAT_REPORT='1', LAKE_NO_BUILD_LOCK='1')
    reset_dir(scratch)
    reports = scratch / 'reports'
    reports.mkdir()

    def compiled(module, start, more):
        """The module's record once compiles start to start + more - 1 a side have run."""
        source = tree / (module.replace('.', '/') + '.lean')
        if not source.is_file():
            raise Refusal(f'{module}: no source {source}')
        (reports / module).mkdir(exist_ok=True)
        for i in range(start, start + more):
            for side in ('without', 'with'):
                olean = scratch / f'{HB_SIDE_DIRS[side]}{i}' / f'{module}.olean'
                olean.parent.mkdir(exist_ok=True)
                usage = olean.with_suffix('.usage') if side == 'with' else None
                if heartbeat_compile(tree, module, source, olean, hb_env, usage):
                    raise Refusal(f'{module}: its compile {side} --usage failed')
                if not olean.with_suffix('.hbreport').is_file():
                    raise Refusal(f'{module}: its compile {side} --usage wrote no heartbeat report')
                olean.with_suffix('.hbreport').replace(reports / module / f'{side}{i}.hbreport')
        texts = {side: [(reports / module / f'{side}{i}.hbreport').read_text() for i in range(start + more)]
                 for side in ('without', 'with')}
        return hb_record(module, texts['without'], texts['with'],
                         nonempty_file(scratch / f'{HB_SIDE_DIRS["with"]}0' / f'{module}.bodyreads'))

    def scheduled(module, record=None):
        record = record or compiled(module, 0, 1)
        while more := hbschedule(record):
            record = compiled(module, record['compiles'], more)
        return record

    def each(function, items):
        with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 1) as pool:
            return list(pool.map(function, items))

    fork_nonzero = hb_nonzero(fork)
    records = each(scheduled, modules)
    added, extended = [], []
    while fork_nonzero + hb_nonzero(records) < HB_TARGET_NONZERO and rest and len(records) < max_modules:
        size = min(HB_ADD_MODULES, max_modules - len(records))
        batch, rest = rest[:size], rest[size:]
        added.append(batch)
        records += each(scheduled, batch)
    if fork_nonzero + hb_nonzero(records) < HB_TARGET_NONZERO:
        extended = [r['module'] for r in records if any('d' in verdict for _, verdict in hb_verdicts(r))]
        compiles = {r['module']: r['compiles'] for r in records}
        again = dict(zip(extended, each(lambda m: scheduled(m, compiled(m, compiles[m], HB_EXTEND)), extended)))
        records = [again.get(r['module'], r) for r in records]
    pack_zst(reports, out / 'hbreports.tar.zst')
    (out / 'heartbeats.json').write_text(json.dumps(
        {'format': HB_FORMAT, **half, 'asked': value, 'modules': modules, 'added': added, 'extended': extended,
         'fork_nonzero': fork_nonzero, 'values': records}, indent=1))


def toolchain_commit(url):
    """The fork commit a toolchain URL names: the path component after `toolchains/`, else UNKNOWN."""
    parts = urllib.parse.urlparse(url).path.split('/')
    return next((commit for name, commit in zip(parts, parts[1:]) if name == 'toolchains' and commit), UNKNOWN)


def read_half(spec):
    """The stored values of one half of c-heartbeats: the heartbeats.json of a local directory or gs:// prefix."""
    data = open_store(str(spec)).read_bytes('heartbeats.json')
    stored = json.loads(data) if data is not None else {}
    if stored.get('format') != HB_FORMAT:
        raise Refusal(f'{spec} holds no heartbeats.json of format {HB_FORMAT}')
    return stored


def same_half(fork, run, where):
    """Refuses two halves of c-heartbeats where the fork half names no fork commit and toolchain, or another."""
    names = [(half['fork_commit'], half['toolchain_sha256']) for half in (fork, run)]
    if None in names[0]:
        raise Refusal(f'{where}: the fork half names no fork commit and toolchain (forkhb without --commit and '
                      '--sha256)')
    if names[0] != names[1]:
        raise Refusal(f'{where}: the fork half is of fork commit {names[0][0]} and toolchain {names[0][1]}, the run of '
                      f'{names[1][0]} and {names[1][1]}')


@contextlib.contextmanager
def zstd_tar(path):
    proc = subprocess.Popen(['zstd', '-dc', '-q', str(path)], stdout=subprocess.PIPE)
    try:
        with tarfile.open(fileobj=proc.stdout, mode='r|') as tar:
            yield tar
    finally:
        proc.stdout.close()
        proc.wait()


def build_dirs(tree):
    """The `.lake/build` directories of the root package and of each package Lake built in the tree (path
    dependencies, and git dependencies under `.lake/packages`)."""
    found = []
    for root, dirs, _ in os.walk(tree):
        if os.path.basename(root) == '.lake':
            if 'build' in dirs:
                found.append(Path(root) / 'build')
            dirs[:] = [d for d in dirs if d == 'packages']
    return sorted(found)


def record_module(name):
    """The module whose usage record a records.tar.zst member holds, or None: its path below `.lake/build/lib/lean`."""
    head, sep, rel = name.rpartition('.lake/build/lib/lean/')
    if not sep or (head and not head.endswith('/')):
        return None
    stem, dot, _ = rel.rpartition('.')
    return stem.replace('/', '.') if dot else None


def usage_from_records(path, module):
    """The `.usage` JSON of `module` in a stored records.tar.zst (its `.usepack`, or a loose `.usage`)."""
    with zstd_tar(path) as tar:
        for member in tar:
            name = member.name[2:] if member.name.startswith('./') else member.name
            if not name.endswith(('.usepack', '.usage')) or record_module(name) != module:
                continue
            data = tar.extractfile(member).read()
            usage = read_usepack(data)['u'] if name.endswith('.usepack') else data
            if usage is None:
                raise Refusal(f'{module}: its usage pack holds no .usage')
            return json.loads(usage)
    raise Refusal(f'{path} holds no usage record of {module}')


def usages_from_records(path, modules=None, transform=None):
    """{module: its `.usage` JSON, or transform of it} of every module a stored records.tar.zst holds a usage record of,
    or of `modules` alone: a real run's records hold tens of GiB of JSON, so only what is asked for is parsed and kept."""
    out = {}
    with zstd_tar(path) as tar:
        for member in tar:
            name = member.name[2:] if member.name.startswith('./') else member.name
            module = record_module(name) if name.endswith(('.usepack', '.usage')) else None
            if module is None or not member.isfile() or (modules is not None and module not in modules):
                continue
            data = tar.extractfile(member).read()
            usage = read_usepack(data)['u'] if name.endswith('.usepack') else data
            if usage is not None:
                try:
                    usage = json.loads(usage)
                except ValueError:
                    raise Refusal(f'{path}: {name} is not a usage record') from None
                out[module] = transform(usage) if transform else usage
    return out


def pack_records(tree, out):
    """records.tar.zst: every usage record under the tree's package build directories, by its path in the tree."""
    suffixes = {'.usepack', '.usage', '.resolved', '.usekey', '.bodyreads'}
    members = sorted(p for build in build_dirs(tree) for p in build.rglob('*') if p.is_file() and p.suffix in suffixes)
    with open(out, 'wb') as sink:
        proc = subprocess.Popen(['zstd', '-q', '-T0', '-c'], stdin=subprocess.PIPE, stdout=sink)
        with tarfile.open(fileobj=proc.stdin, mode='w|') as tar:
            for path in members:
                tar.add(str(path), arcname=str(path.relative_to(tree)))
        proc.stdin.close()
        if proc.wait():
            raise Refusal('zstd failed packing the records')


# ---------------------------------------------------------------------------------------------------------------------
# Outputs and the control

LIB_KINDS = ('olean', 'olean.server', 'olean.private', 'ilean', 'ir', 'ir.sig', 'usepack', 'usage', 'resolved', 'usekey')
COMPARED = ('olean', 'olean.server', 'olean.private', 'ilean', 'ir', 'ir.sig', 'c', 'messages')
RECORD_KINDS = ('usepack', 'usage', 'resolved', 'usekey')
MESSAGE_LEVELS = ('info', 'warning', 'error')


def file_sha256(path):
    h = hashlib.sha256()
    try:
        with open(path, 'rb') as f:
            for block in iter(lambda: f.read(1 << 20), b''):
                h.update(block)
    except FileNotFoundError:
        return None
    return h.hexdigest()


def trace_messages(path):
    """The info, warning and error entries of a Lake trace's `log`, in order (its timestamps are not compared)."""
    try:
        trace = json.loads(Path(path).read_text())
    except FileNotFoundError:
        return None
    except ValueError:
        raise Refusal(f'{path} is not JSON') from None
    log = trace.get('log') if isinstance(trace, dict) else None
    return [[e.get('level'), e.get('message')] for e in (log or []) if e.get('level') in MESSAGE_LEVELS]


def collect_outputs(tree):
    """outputs.json: per module of every package the build compiled, the SHA-256 of each output kind and its
    messages."""
    out = {}
    for build in build_dirs(tree):
        lib, ir = build / 'lib/lean', build / 'ir'
        for olean in sorted(lib.rglob('*.olean')):
            rel = olean.relative_to(lib).with_suffix('')
            stem = str(lib / rel)
            entry = {kind: file_sha256(f'{stem}.{kind}') for kind in LIB_KINDS}
            entry['c'] = file_sha256(f'{ir / rel}.c')
            entry['messages'] = trace_messages(f'{stem}.trace')
            module = '.'.join(rel.parts)
            if module in out:
                raise Refusal(f'{module} has outputs in two package build directories')
            out[module] = entry
    return out


def control(kept, arm_outputs, fresh_outputs, fresh_compiled, excepted):
    """measure.py's control on an arm: each kept module's outputs against the fresh phase's compile of it."""
    differ, records_only, missing, named = [], 0, [], []
    for module in sorted(kept):
        mine, theirs = arm_outputs.get(module), fresh_outputs.get(module)
        if mine is None or theirs is None or module not in fresh_compiled:
            missing.append(module)
            continue
        kinds = []
        for kind in COMPARED:
            if mine.get(kind) != theirs.get(kind):
                if (module, kind) in excepted:
                    named.append({'module': module, 'kind': kind, 'exception': excepted[(module, kind)]})
                else:
                    kinds.append(kind)
        if kinds:
            differ.append({'module': module, 'kinds': kinds, 'arm': {k: mine.get(k) for k in kinds},
                           'fresh': {k: theirs.get(k) for k in kinds}})
        elif any(mine.get(k) != theirs.get(k) for k in RECORD_KINDS):
            records_only += 1
    figures = {'kept_compared': len(kept) - len(missing), 'kept_outputs_differ': len(differ),
               'kept_records_differ_only': records_only, 'kept_missing_from_a_side': len(missing),
               'differ': differ, 'missing': missing}
    return figures, named


# ---------------------------------------------------------------------------------------------------------------------
# Stores and downloads (gs:// through the JSON API with the metadata server's token)

METADATA = 'http://169.254.169.254/computeMetadata/v1/'


def metadata(path, timeout=3):
    request = urllib.request.Request(METADATA + path, headers={'Metadata-Flavor': 'Google'})
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return response.read().decode()


def machine_info():
    """The machine a phase ran on. GKE's metadata server answers no machine type to a pod, so the type is the node's
    shape as the pod sees it under runc (its vCPUs and memory: one shape per machine type of a family), beside the CPU
    model and the node's name (CHAIN_NODE, the pod's spec.nodeName), by which `kubectl get node` gives the type."""
    try:
        machine_type = metadata('instance/machine-type').rsplit('/', 1)[-1]
    except (OSError, ValueError):
        machine_type = UNKNOWN
    cpu_model, mem_kib = UNKNOWN, None
    with contextlib.suppress(OSError):
        for line in Path('/proc/cpuinfo').read_text().splitlines():
            if line.startswith('model name'):
                cpu_model = line.split(':', 1)[1].strip()
                break
    with contextlib.suppress(OSError, ValueError, IndexError, StopIteration):
        mem_kib = next(int(line.split()[1]) for line in Path('/proc/meminfo').read_text().splitlines()
                       if line.startswith('MemTotal:'))
    if machine_type == UNKNOWN and mem_kib and os.cpu_count():
        machine_type = f'shape:{os.cpu_count()}vcpu-{round(mem_kib / (1 << 20))}gib'
    return {'type': machine_type, 'cpu_model': cpu_model, 'nproc': os.cpu_count(),
            'node': os.environ.get('CHAIN_NODE') or UNKNOWN}


# The container's cgroup v2 CPU limit: `<quota> <period>`, or `max <period>` where it sets none.
CGROUP_CPU_MAX = Path('/sys/fs/cgroup/cpu.max')


def build_jobs():
    """How many commands a phase's Lake runs at once (LEAN_NUM_THREADS, which Lake.buildSlotCount and Lean's task pool
    read): the container's CPU limit (CGROUP_CPU_MAX, rounded up), else the processors this process may use. Lake's
    own default is the node's processors, so under a lower limit each module's seconds would count its wait for a
    CPU."""
    with contextlib.suppress(OSError, ValueError):
        quota, period = CGROUP_CPU_MAX.read_text().split()[:2]
        if quota != 'max' and int(period) > 0 and int(quota) > 0:
            return {'jobs': -(-int(quota) // int(period)), 'from': 'cpu.max'}
    return {'jobs': len(os.sched_getaffinity(0)) or os.cpu_count() or 1, 'from': 'nproc'}


def jobs_readback(tree, env):
    """Refuses a tree whose tools/lakecache.sh, which tools/lb.sh sources, sets another LEAN_NUM_THREADS than env's."""
    if not (Path(tree) / 'tools/lakecache.sh').is_file():
        return
    value = tool_output(['bash', '-c', 'cd "$1" && { . tools/lakecache.sh; printf %s "${LEAN_NUM_THREADS-}"; }', '-',
                         str(tree)], env, 'sourcing tools/lakecache.sh')
    if value != env['LEAN_NUM_THREADS']:
        raise Refusal(f'tools/lakecache.sh sets LEAN_NUM_THREADS to {value!r}, not the harness\'s '
                      f'{env["LEAN_NUM_THREADS"]}')


class Gcs:
    API = 'https://storage.googleapis.com'

    def __init__(self):
        self._token, self._expiry = None, 0.0

    def headers(self):
        now = datetime.datetime.now(datetime.timezone.utc).timestamp()
        if self._token is None or now > self._expiry - 60:
            token = json.loads(metadata('instance/service-accounts/default/token', timeout=10))
            self._token, self._expiry = token['access_token'], now + token['expires_in']
        return {'Authorization': f'Bearer {self._token}'}

    def object_url(self, bucket, name):
        return f'{self.API}/storage/v1/b/{bucket}/o/{urllib.parse.quote(name, safe="")}'

    def download(self, bucket, name, dest):
        """Whether the object exists; its bytes go to `dest`."""
        request = urllib.request.Request(self.object_url(bucket, name) + '?alt=media', headers=self.headers())
        try:
            with urllib.request.urlopen(request, timeout=600) as response, open(dest, 'wb') as out:
                shutil.copyfileobj(response, out, 1 << 22)
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return False
            raise Refusal(f'gs://{bucket}/{name}: HTTP {e.code}') from None
        return True

    CHUNK = 256 << 20

    def upload(self, bucket, name, path):
        """A simple upload, or for a file over one chunk a resumable session sent chunk by chunk, so that a checkpoint
        of many GiB is not one request."""
        size = Path(path).stat().st_size
        quoted = urllib.parse.quote(name, safe='')
        what = f'upload of gs://{bucket}/{name}'
        if size <= self.CHUNK:
            with open(path, 'rb') as data:
                send(urllib.request.Request(
                    f'{self.API}/upload/storage/v1/b/{bucket}/o?uploadType=media&name={quoted}', data=data,
                    method='POST', headers={**self.headers(), 'Content-Type': 'application/octet-stream',
                                            'Content-Length': str(size)}), what)
            return
        start = urllib.request.Request(f'{self.API}/upload/storage/v1/b/{bucket}/o?uploadType=resumable&name={quoted}',
                                       data=b'', method='POST', headers={**self.headers(), 'Content-Length': '0'})
        with urllib.request.urlopen(start, timeout=120) as response:
            session = response.headers['Location']
        with open(path, 'rb') as data:
            for offset in range(0, size, self.CHUNK):
                chunk = data.read(self.CHUNK)
                # GCS answers 308 to every chunk but the last: the session keeps it and waits for the next
                send(urllib.request.Request(session, data=chunk, method='PUT', headers={
                    **self.headers(), 'Content-Length': str(len(chunk)),
                    'Content-Range': f'bytes {offset}-{offset + len(chunk) - 1}/{size}'}), f'{what} at byte {offset}',
                    ok=(308,))


def send(request, what, ok=()):
    try:
        urllib.request.urlopen(request, timeout=3600).close()
    except urllib.error.HTTPError as e:
        if e.code not in ok:
            raise Refusal(f'{what}: HTTP {e.code}') from None


def split_gs(url):
    bucket, _, name = url[len('gs://'):].partition('/')
    return bucket, name.strip('/')


class LocalStore:
    def __init__(self, root):
        self.root = Path(root)

    def read_bytes(self, rel):
        path = self.root / rel
        return path.read_bytes() if path.is_file() else None

    def get_file(self, rel, dest):
        path = self.root / rel
        return path if path.is_file() else None

    def put_file(self, rel, path):
        target = self.root / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, target)


class GcsStore:
    def __init__(self, url):
        self.bucket, self.prefix = split_gs(url)
        self.gcs = Gcs()

    def name(self, rel):
        return f'{self.prefix}/{rel}' if self.prefix else rel

    def read_bytes(self, rel):
        with tempfile.NamedTemporaryFile() as f:
            return Path(f.name).read_bytes() if self.gcs.download(self.bucket, self.name(rel), f.name) else None

    def get_file(self, rel, dest):
        Path(dest).parent.mkdir(parents=True, exist_ok=True)
        return Path(dest) if self.gcs.download(self.bucket, self.name(rel), dest) else None

    def put_file(self, rel, path):
        self.gcs.upload(self.bucket, self.name(rel), path)


def open_store(spec):
    return GcsStore(spec) if spec.startswith('gs://') else LocalStore(spec)


def store_role(spec):
    return (split_gs(spec)[1] if spec.startswith('gs://') else str(Path(spec))).rstrip('/').rsplit('/', 1)[-1]


def fetch(url, work, sha256=None):
    """A local file holding URL's bytes (checked against `sha256` when given)."""
    if not url.startswith(('gs://', 'https://')):
        path = Path(url)
        if not path.is_file():
            raise Refusal(f'{url}: no such file')
    else:
        downloads = Path(work) / 'downloads'
        downloads.mkdir(parents=True, exist_ok=True)
        path = downloads / (sha256 or hashlib.sha256(url.encode()).hexdigest())
        if not (path.is_file() and (sha256 is None or file_sha256(path) == sha256)):
            stamp(f'download {url}')
            if url.startswith('gs://'):
                if not Gcs().download(*split_gs(url), path):
                    raise Refusal(f'{url}: no such object')
            else:
                with urllib.request.urlopen(url, timeout=600) as response, open(path, 'wb') as out:
                    shutil.copyfileobj(response, out, 1 << 22)
    if sha256 is not None and file_sha256(path) != sha256:
        raise Refusal(f'{url}: its SHA-256 is not {sha256}')
    return path


# ---------------------------------------------------------------------------------------------------------------------
# Trees, sources and the toolchain

def reset_dir(path):
    path = Path(path)
    if path.exists():
        shutil.rmtree(path)
    path.mkdir(parents=True)


def clear_sources(tree):
    """Removes every file of the restored base tree that is not under a `.lake` directory, so that HEAD's archive
    replaces BASE's sources while the build state of the root package and of each path or git dependency stays."""
    for root, dirs, files in os.walk(tree):
        dirs[:] = [d for d in dirs if d != '.lake']
        for name in files:
            os.unlink(os.path.join(root, name))
        for name in dirs:
            if os.path.islink(os.path.join(root, name)):
                os.unlink(os.path.join(root, name))


def pipe(producer, consumer, what):
    first = subprocess.Popen(producer, stdout=subprocess.PIPE)
    second = subprocess.run(consumer, stdin=first.stdout)
    first.stdout.close()
    if first.wait() or second.returncode:
        raise Refusal(f'{what} failed')


def unpack_zst(archive, dest):
    pipe(['zstd', '-dc', '-q', str(archive)], ['tar', '-x', '-C', str(dest)], f'unpacking {archive}')


def pack_zst(source, out):
    pipe(['tar', '-C', str(source), '-cf', '-', '.'], ['zstd', '-q', '-T0', '-3', '-f', '-o', str(out)],
         f'packing {source}')


class Sources:
    """The run's commits, from a Git bundle or from one `git archive` tar.zst per commit."""

    def __init__(self, args):
        self.bundle, self.archives = args.repo_bundle and url_spec(args.repo_bundle, '--repo-bundle'), {}
        for spec in args.source_archive or ():
            commit, sep, rest = spec.partition('=')
            url, _, sha = rest.rpartition('#')
            if not sep or not url or not re.fullmatch(r'[0-9a-f]{64}', sha):
                raise Refusal(f'--source-archive {spec!r} is not COMMIT=URL#SHA256')
            self.archives[commit] = (url, sha)
        if bool(self.bundle) == bool(self.archives):
            raise Refusal('give exactly one of --repo-bundle and --source-archive')
        if self.bundle and not self.bundle[0].startswith(('gs://', 'https://')) and not Path(self.bundle[0]).is_file():
            raise Refusal(f'--repo-bundle {self.bundle[0]}: no such file')

    def require(self, commits):
        missing = [c for c in commits if self.archives and c not in self.archives]
        if missing:
            raise Refusal(f'no --source-archive for {", ".join(missing)}')

    def extract(self, commit, dest, work):
        self.require([commit])
        if self.archives:
            url, sha = self.archives[commit]
            unpack_zst(fetch(url, work, sha), dest)
            return
        bundle = fetch(self.bundle[0], work, self.bundle[1]).resolve()
        repo = Path(work) / f'repo-{file_sha256(bundle)[:16]}.git'
        if not repo.is_dir():
            git(['clone', '-q', '--bare', str(bundle), str(repo)], f'cloning {bundle}')
        pipe(['git', '-C', str(repo), 'archive', '--format=tar', commit], ['tar', '-x', '-C', str(dest)],
             f'git archive of {commit}')


def url_spec(spec, flag):
    """(URL, SHA-256 or None) of `URL[#SHA256]`; a URL that is not local must name its SHA-256."""
    url, sep, sha = spec.rpartition('#')
    if not sep:
        url, sha = spec, None
    if sha is not None and not re.fullmatch(r'[0-9a-f]{64}', sha):
        raise Refusal(f'{flag} {spec!r} is not URL#SHA256')
    if sha is None and url.startswith(('gs://', 'https://')):
        raise Refusal(f'{flag} {spec!r}: a downloaded input names its SHA-256 (URL#SHA256)')
    return url, sha


def git(argv, what, cwd=None, env=None):
    proc = subprocess.run(['git', *argv], cwd=cwd, env=env, capture_output=True, text=True)
    if proc.returncode:
        raise Refusal(f'{what}: {proc.stderr.strip()}')


def apply_patch(tree, patch):
    """`git apply --check`, then `git apply`, in the tree (no repository: git must not find an enclosing one)."""
    env = {**os.environ, 'GIT_CEILING_DIRECTORIES': str(Path(tree).resolve().parent)}
    patch = str(Path(patch).resolve())
    git(['apply', '--check', patch], f'the patch {patch} does not apply', cwd=tree, env=env)
    git(['apply', patch], f'the patch {patch} did not apply', cwd=tree, env=env)


def prepare_toolchain(url, sha256, work):
    """The unpacked toolchain's directory that holds bin/lean."""
    root = Path(work) / 'toolchains' / sha256
    if not (root / '.unpacked').is_file():
        archive = fetch(url, work, sha256)
        reset_dir(root)
        unpack_zst(archive, root)
        (root / '.unpacked').write_text(url + '\n')
    # an installed toolchain holds bin/lean at its top or under one directory; a stage1 tarball under build/release/stage1
    found = sorted(p for p in [root / 'bin/lean', *root.glob('*/bin/lean'), *root.glob('*/*/bin/lean'),
                               *root.glob('*/*/*/bin/lean')] if p.is_file())
    if not found:
        raise Refusal(f'the toolchain {url} holds no bin/lean')
    return found[0].parent.parent.resolve()


# Inherited variables that would choose another toolchain, cache, checker or record setting than the phase's
CLEARED = ('ELAN', 'ELAN_HOME', 'ELAN_TOOLCHAIN', 'LAKE', 'LAKE_HOME', 'LEAN', 'LEAN_GITHASH', 'LEAN_PATH',
           'LEAN_SRC_PATH', 'LEAN_NUM_THREADS', 'LAKE_KEPT_CHECKER', 'LAKE_KEPT_EXCLUDE', 'LAKE_USAGE_CUTOFF_TRACE',
           'LAKE_CACHE_TOKEN_CMD', 'LAKE_CONFIG', 'LAKE_USAGE_DECISIONS', 'LAKE_USAGE_KEYS_OFF',
           'LAKE_USAGE_CUTOFF_KEEP', 'LEAN_CC', 'BUILD_REMOTE_CONFIG_DIR', 'MACHCSL_BUILD_SERVICE')


def cache_off_env(work):
    """The environment of every build and read-back: the gate's cache-off idiom (tools/ci-gate/lean_runner.py)."""
    work = Path(work)
    cache = work / 'lake-cache-file'
    work.mkdir(parents=True, exist_ok=True)
    cache.write_bytes(b'')
    home = work / 'home'
    home.mkdir(exist_ok=True)
    env = {k: v for k, v in os.environ.items() if k not in CLEARED and not k.startswith('LAKE_REMOTE')}
    env.update(HOME=str(home), LB_BENCHMARK='1', LAKE_ARTIFACT_CACHE='false', MACHCSL_LAKE_REMOTE='off',
               LAKE_CACHE_DIR=str(cache), LAKE_USAGE_CUTOFF='true')
    return env


def tool_output(argv, env, what):
    proc = subprocess.run(argv, env=env, capture_output=True, text=True)
    if proc.returncode:
        raise Refusal(f'{what} exited {proc.returncode}: {proc.stderr.strip()[-500:]}')
    return proc.stdout.strip()


def toolchain_env(home, work):
    env = cache_off_env(work)
    env.update(PATH=f'{home / "bin"}:{env.get("PATH", "")}', LEAN_SYSROOT=str(home))
    # tools/lb.sh puts these first on its own PATH: the lean and lake it runs must still be the toolchain's
    found = tool_output(['bash', '-c', 'PATH="$HOME/.elan/bin:/theorem/llvm-bin:$PATH"; command -v lean; command -v lake'],
                        env, 'the lookup of lean and lake').split('\n')
    want = [str(home / 'bin/lean'), str(home / 'bin/lake')]
    if found != want:
        raise Refusal(f'tools/lb.sh would run {found}, not {want}')
    return env


def run_build(tree, targets, env, log):
    """One build of the targets through the tree's tools/lb.sh; its exit code."""
    with open(log, 'w') as out:
        return subprocess.run(['bash', 'tools/lb.sh', *targets, '-v'], cwd=tree, env=env, stdout=out,
                              stderr=subprocess.STDOUT).returncode


def readback(tree, keys_off, round_keys, env):
    """LAKE_USAGE_KEYS_OFF as the tree's tools/lakecache.sh leaves it for KEYS_OFF, and the keys it adds."""
    if not (Path(tree) / 'tools/lakecache.sh').is_file():
        raise Refusal(f'{tree} has no tools/lakecache.sh')
    value = tool_output(['bash', '-c', 'cd "$1" && { . tools/lakecache.sh; printf %s "${LAKE_USAGE_KEYS_OFF-}"; }', '-',
                         str(tree)], {**env, 'LAKE_USAGE_KEYS_OFF': ','.join(keys_off)}, 'sourcing tools/lakecache.sh')
    read = [k for k in value.split(',') if k]
    dropped = [k for k in keys_off if k not in read]
    if dropped:
        raise Refusal(f'tools/lakecache.sh reads LAKE_USAGE_KEYS_OFF back as {value!r}, without {", ".join(dropped)}')
    added = [k for k in read if k not in keys_off]
    in_round = [k for k in added if k in round_keys]
    if in_round:
        raise Refusal(f'tools/lakecache.sh adds {", ".join(in_round)}, keys of the round being measured')
    return value, added


# ---------------------------------------------------------------------------------------------------------------------
# Phases

BUILD_PHASES = ('base', 'fresh', 'arm', 'overhead-before', 'overhead-head')
SAFE = re.compile(r'[A-Za-z0-9][A-Za-z0-9._+-]*')


def read_targets(values, work=None):
    """Modules, or @LIST with one per line: a local file, or URL#SHA256 downloaded under `work` (a run stages a long
    list, because a Job's argument list cannot hold it)."""
    out = []
    for value in values:
        if not value.startswith('@'):
            out.append(value)
            continue
        url, sha = url_spec(value[1:], '--target')
        if work is None and url.startswith(('gs://', 'https://')):
            raise Refusal(f'{value}: only a run downloads a list')
        out += [line.strip() for line in fetch(url, work, sha).read_text().splitlines() if line.strip()]
    return out


def targets_digest(head, base):
    text = ' '.join(sorted(head)) + '\n' + ' '.join(sorted(base))
    return hashlib.sha256(text.encode()).hexdigest()[:16]


def keys_list(text):
    keys = [k for k in (text or '').split(',') if k]
    unknown = [k for k in keys if k not in KNOWN_KEYS]
    if unknown:
        raise Refusal(f'unknown keys {", ".join(unknown)} (known: {", ".join(KNOWN_KEYS)})')
    return keys


def arm_phase(keys_off):
    return 'arm-' + '+'.join(sorted(keys_off)) if keys_off else 'arm-all'


def fresh_phase(heartbeats):
    return f'fresh-hb{heartbeats.replace(",", "+")}' if heartbeats else 'fresh'


def phase_identity(args, phase):
    identity = {'role': args.role, 'run': args.run, 'base': args.base, 'head': args.head,
                'targets_digest': targets_digest(args.target, args.base_target), 'toolchain_sha256': args.sha256}
    if phase.startswith('overhead-'):
        # the head toolchain of the overhead pair, so that a pair is built together and stored together
        identity['pair'] = getattr(args, 'pair', args.sha256)
    else:
        identity['patch'] = args.patch_id or 'none'
    identity['phase'] = phase
    if phase != 'seconds':
        # a phase stored at another job count is built again, not reused beside this Job's phases
        identity['build_jobs'] = build_jobs()['jobs']
    if phase.startswith('fresh-hb'):
        identity.update(heartbeats=HB_FORMAT, heartbeats_cap=args.heartbeats_cap)
    return identity


def phase_rel(identity):
    """A phase's place in the store. An overhead phase builds without the patch and is kept apart from the arms'
    phases, so that a report reads it beside the arms of any toolchain; its own toolchain is part of its place."""
    top = f'{identity["run"]}/{identity["base"]}-{identity["head"]}'
    if identity['phase'].startswith('overhead-'):
        return f'{top}/overhead/{identity["pair"]}/{identity["targets_digest"]}/{identity["phase"]}'
    return f'{top}/{identity["toolchain_sha256"]}/{identity["patch"]}/{identity["targets_digest"]}/{identity["phase"]}'


def check_phase_args(args):
    args.target = read_targets(args.target, args.work)
    args.base_target = read_targets(args.base_target, args.work) if args.base_target else list(args.target)
    for name in ('run', 'base', 'head'):
        if not SAFE.fullmatch(getattr(args, name)):
            raise Refusal(f'--{name} {getattr(args, name)!r} is not a path component')
    if store_role(args.store) != args.role:
        raise Refusal(f'the store {args.store} is not the {args.role} role\'s (its last component is the role)')
    if not re.fullmatch(r'[0-9a-f]{64}', args.sha256):
        raise Refusal('--sha256 is not a SHA-256')
    if bool(args.patch) != bool(args.patch_id) or (args.patch_id and not SAFE.fullmatch(args.patch_id)):
        raise Refusal('--patch and --patch-id go together, and the id is a path component')
    if args.patch:
        url, sha = url_spec(args.patch, '--patch')
        args.patch = str(fetch(url, args.work, sha))
    if args.heartbeats and not re.fullmatch(r'[0-9]+|[^,/\s]+(,[^,/\s]+)*', args.heartbeats):
        raise Refusal(f'--heartbeats {args.heartbeats!r} is neither N nor a module list')
    args.round_keys = keys_list(args.round_keys)
    if args.heartbeats and args.heartbeats.isdigit() and args.heartbeats_cap < int(args.heartbeats):
        raise Refusal(f'--heartbeats-cap {args.heartbeats_cap} is below --heartbeats {args.heartbeats}')
    args.half = {'fork_commit': toolchain_commit(args.toolchain), 'toolchain_sha256': args.sha256}
    args.fork_half = read_half(args.fork_hb) if args.fork_hb else None
    if args.fork_half is not None:
        same_half(args.fork_half, args.half, f'--fork-hb {args.fork_hb}')


def stored_ok(store, rel, identity):
    data = store.read_bytes(f'{rel}/result.json')
    if data is None:
        return False
    result = json.loads(data)
    return result.get('status') == 'ok' and result.get('identity') == identity


def same_machine(store, base_rel, phase, machine):
    """Refuses a phase, before it builds, whose machine differs in type or CPU model from the one the run's stored base
    phase ran on: a run's Jobs all use one machine type and CPU model, so a Job that lands on another is resubmitted."""
    data = store.read_bytes(f'{base_rel}/result.json')
    first = (json.loads(data).get('machine') or {}) if data is not None else None
    if first is not None and (first.get('type'), first.get('cpu_model')) != (machine['type'], machine['cpu_model']):
        raise Refusal(f'{phase}: this Job runs on {machine["type"]}, {machine["cpu_model"]}, and the run\'s base phase '
                      f'ran on {first.get("type")}, {first.get("cpu_model")}: resubmit it')


def same_jobs(store, base_rel, phase, jobs):
    """Refuses a phase, before it builds, whose Lake would run another number of commands at once than the run's stored
    base phase did, or beside a base that recorded none: the run's seconds come from builds at one job count."""
    data = store.read_bytes(f'{base_rel}/result.json')
    if data is None:
        return
    first = (json.loads(data).get('build_jobs') or {}).get('jobs')
    if first != jobs:
        raise Refusal(f'{phase}: this Job runs Lake with {jobs} commands at once, and the run\'s base phase ran it '
                      f'with {first if first is not None else "an unrecorded count"}: build the base again')


def run_phase(args, store, sources, kind, keys_off=(), force=False):
    if kind == 'arm':
        phase = arm_phase(keys_off)
    elif kind == 'fresh':
        phase = fresh_phase(args.heartbeats)
    else:
        phase = kind
    identity = phase_identity(args, phase)
    rel = phase_rel(identity)
    if stored_ok(store, rel, identity) and not force:
        stamp(f'{phase}: stored under its identity, skipped')
        return 0
    machine = machine_info()
    if kind in ('fresh', 'arm'):
        base_rel = phase_rel(phase_identity(args, 'base'))
        same_machine(store, base_rel, phase, machine)
        same_jobs(store, base_rel, phase, identity['build_jobs'])
    stamp(f'{phase}: start')
    work = Path(args.work).resolve()
    out = work / 'phases' / phase
    reset_dir(out)
    result = {'identity': identity, 'start': utc_now(), 'machine': machine, 'targets': args.target,
              'base_targets': args.base_target, 'toolchain': {'url': args.toolchain, 'sha256': args.sha256},
              'patch_id': args.patch_id}
    try:
        if kind == 'seconds':
            result.update(phase_seconds(args, store, out, work))
        else:
            result.update(phase_build(args, store, sources, kind, list(keys_off), phase, out, work))
        result['status'] = 'ok'
    except BuildFailed as e:
        result.update(status='failed', message=str(e))
    except Refusal as e:
        if not (out / 'build.log').is_file():
            raise
        result.update(status='refused', message=str(e))
    result['end'] = utc_now()
    for path in sorted(out.iterdir()):
        store.put_file(f'{rel}/{path.name}', path)
    (out / 'result.json').write_text(json.dumps(result, indent=2, sort_keys=True))
    store.put_file(f'{rel}/result.json', out / 'result.json')
    stamp(f'{phase}: {result["status"]}')
    return 0 if result['status'] == 'ok' else 2


def phase_seconds(args, store, out, work):
    fresh = phase_rel(phase_identity(args, fresh_phase(args.heartbeats)))
    times = store.read_bytes(f'{fresh}/module-times.tsv')
    if times is None:
        raise Refusal(f'no stored {fresh_phase(args.heartbeats)} phase to take module times from')
    if not args.whatran:
        raise Refusal('seconds needs --whatran')
    executed, _ = read_whatran(fetch(args.whatran, work).read_text())
    fresh_times = read_module_times(times.decode())
    table = {m: round(ms / 1000, 3) for m, (ms, _) in fresh_times.items()}
    table.update(executed)
    from_fresh = sorted(m for m in fresh_times if m not in executed)
    (out / 'seconds.json').write_text(json.dumps({'seconds': table, 'from_fresh': from_fresh}, indent=1,
                                                 sort_keys=True))
    return {'whatran': args.whatran}


def phase_build(args, store, sources, kind, keys_off, phase, out, work):
    commit = args.base if kind == 'base' else args.head
    targets = args.base_target if kind == 'base' else args.target
    sources.require([commit])
    home = prepare_toolchain(args.toolchain, args.sha256, work)
    env = toolchain_env(home, work)
    extra = {'lean_githash': tool_output(['lean', '--githash'], env, 'lean --githash'),
             'lake_version': tool_output(['lake', '--version'], env, 'lake --version')}
    tree = Path(args.abs)
    reset_dir(tree)
    if kind == 'arm':
        checkpoint = phase_rel(phase_identity(args, 'base')) + '/workspace.tar.zst'
        local = store.get_file(checkpoint, work / 'checkpoint.tar.zst')
        if local is None:
            raise Refusal(f'no stored base checkpoint {checkpoint}')
        unpack_zst(local, tree)
        clear_sources(tree)
    sources.extract(commit, tree, work)
    if args.patch and not kind.startswith('overhead-'):
        apply_patch(tree, args.patch)
    if kind == 'arm':
        value, added = readback(tree, keys_off, args.round_keys, env)
        (out / 'keys_off_readback').write_text(value + '\n')
        extra.update(keys_off=keys_off, keys_off_readback=value, keys_off_added=added)
        env['LAKE_USAGE_KEYS_OFF'] = ','.join(keys_off)
    clang = tree / 'tools/clang/install.sh'
    if clang.is_file():
        proc = subprocess.run(['bash', str(clang), str(work / 'clang')], cwd=tree, env=env, capture_output=True,
                              text=True)
        if proc.returncode or not proc.stdout.strip():
            raise Refusal(f'tools/clang/install.sh failed: {proc.stderr.strip()[-500:]}')
        env['LEAN_CC'] = proc.stdout.strip().splitlines()[-1]
        extra['lean_cc_version'] = tool_output([env['LEAN_CC'], '--version'], env, 'LEAN_CC --version').split('\n')[0]
    decisions = out / 'decisions.jsonl'
    if kind in ('base', 'fresh', 'arm'):
        env['LAKE_USAGE_DECISIONS'] = str(decisions)
    if kind in ('fresh', 'overhead-before', 'overhead-head'):
        env['LAKE_USAGE_CUTOFF_KEEP'] = 'false'
    if kind == 'fresh':
        extra['heartbeats_asked'] = args.heartbeats
    extra['build_jobs'] = build_jobs()
    env['LEAN_NUM_THREADS'] = str(extra['build_jobs']['jobs'])
    jobs_readback(tree, env)
    code = run_build(tree, targets, env, out / 'build.log')
    extra['exit_code'] = code
    if code:
        raise BuildFailed(f'tools/lb.sh exited {code}')
    shutil.copyfile(tree / '.lake/module-times.tsv', out / 'module-times.tsv')
    read_module_times((out / 'module-times.tsv').read_text())
    (out / 'outputs.json').write_text(json.dumps(collect_outputs(tree), sort_keys=True))
    if kind in ('base', 'fresh', 'arm'):
        read_phase(decisions.read_text() if decisions.is_file() else '')
    if kind in ('base', 'fresh'):
        pack_records(tree, out / 'records.tar.zst')
    if kind == 'fresh' and args.heartbeats:
        run_heartbeats(tree, args.heartbeats, env, work / 'heartbeats', out, args.half, args.heartbeats_cap,
                       args.fork_half['values'] if args.fork_half else [])
    if kind == 'base':
        pack_zst(tree, out / 'workspace.tar.zst')
    return extra


def parse_phase_list(text):
    phases = []
    for entry in (text or '').split(','):
        if entry in ('base', 'fresh', 'seconds', 'overhead-before', 'overhead-head'):
            phases.append((entry, []))
        elif entry.startswith('arm:'):
            phases.append(('arm', keys_list(entry[len('arm:'):].replace('+', ','))))
        else:
            raise Refusal(f'--phases entry {entry!r} is not a phase')
    return phases


def cmd_phase(args):
    check_phase_args(args)
    store = open_store(args.store)
    before = args
    if args.command == 'run':
        phases = parse_phase_list(args.phases)
        if any(kind == 'overhead-before' for kind, _ in phases) != bool(args.before_toolchain):
            raise Refusal('a run lists overhead-before exactly when it names --before-toolchain')
        if args.before_toolchain:
            if not any(kind == 'overhead-head' for kind, _ in phases):
                raise Refusal('overhead-before is built beside overhead-head: list both')
            url, sha = url_spec(args.before_toolchain, '--before-toolchain')
            if sha is None:
                raise Refusal('--before-toolchain names its SHA-256 (URL#SHA256)')
            before = argparse.Namespace(**{**vars(args), 'toolchain': url, 'sha256': sha, 'pair': args.sha256})
    elif args.command == 'arm':
        phases = [('arm', keys_list(args.rules_off))]
    elif args.command == 'overhead-before':
        raise Refusal('overhead-before is built beside overhead-head: run --phases overhead-before,overhead-head '
                      '--before-toolchain URL#SHA256')
    else:
        phases = [(args.command, [])]
    sources = None
    if any(kind in BUILD_PHASES for kind, _ in phases):
        sources = Sources(args)
        sources.require(sorted({args.base if kind == 'base' else args.head for kind, _ in phases
                                if kind in BUILD_PHASES}))
    arms = [keys for kind, keys in phases if kind == 'arm']
    if arms:
        work = Path(args.work).resolve()
        tree = work / 'readback-tree'
        reset_dir(tree)
        sources.extract(args.head, tree, work)
        if args.patch:
            apply_patch(tree, args.patch)
        env = cache_off_env(work)
        for keys in arms:
            value, added = readback(tree, keys, args.round_keys, env)
            stamp(f'{arm_phase(keys)}: LAKE_USAGE_KEYS_OFF reads back as {value!r}' +
                  (f', adding {", ".join(added)}' if added else ''))
    # a pair whose head is not stored is built whole in this pod, its stored before phase built again
    head_identity = phase_identity(args, 'overhead-head')
    pair_open = any(kind == 'overhead-before' for kind, _ in phases) and not stored_ok(
        store, phase_rel(head_identity), head_identity)
    for kind, keys in phases:
        code = run_phase(before if kind == 'overhead-before' else args, store, sources, kind, keys,
                         force=kind == 'overhead-before' and pair_open)
        if code:
            return code
    return 0


# ---------------------------------------------------------------------------------------------------------------------
# The report

class StoredPhase:
    def __init__(self, path, result):
        self.dir, self.result = path, result
        self.identity = result.get('identity') or {}
        self.name = self.identity.get('phase')

    def text(self, name):
        path = self.dir / name
        return path.read_text() if path.is_file() else None

    def json(self, name):
        text = self.text(name)
        return None if text is None else json.loads(text)


def load_runs(roots):
    """{run: {phase: StoredPhase}} of every result.json under the roots, checked against the phases' identities."""
    runs = {}
    for root in roots:
        for path in sorted(Path(root).rglob('result.json')):
            phase = StoredPhase(path.parent, json.loads(path.read_text()))
            identity = phase.identity
            if not str(path.parent).endswith(phase_rel(identity)):
                raise Refusal(f'{path} is not stored under its identity {phase_rel(identity)}')
            phases = runs.setdefault(identity['run'], {})
            if phase.name in phases:
                raise Refusal(f'run {identity["run"]} has two {phase.name} phases: {phases[phase.name].dir}, {path.parent}')
            phases[phase.name] = phase
    for run, phases in runs.items():
        common = {p.name: tuple(p.identity.get(k) for k in ('role', 'base', 'head', 'targets_digest'))
                  for p in phases.values()}
        tools = {p.name: (p.identity.get('toolchain_sha256'), p.identity.get('patch'))
                 for p in phases.values() if not p.name.startswith('overhead-')}
        if len(set(common.values())) > 1 or len(set(tools.values())) > 1:
            raise Refusal(f'the phases of run {run} disagree on their identity: {common} {tools}')
        failed = [p.name for p in phases.values() if p.result.get('status') != 'ok']
        if failed:
            raise Refusal(f'run {run}: phases {", ".join(sorted(failed))} did not succeed')
    return runs


def rounded(value, places=3):
    return value if value == UNKNOWN else round(value, places)


def figures(modules, weights, imports):
    if weights is None or imports is None or any(m not in weights for m in modules):
        return {'executed_compiles': len(modules), 'compile_seconds': UNKNOWN, 'chain_seconds': UNKNOWN,
                'chain_modules': UNKNOWN}, None
    w = {m: weights[m] for m in modules}
    seconds, path = chain(imports, w)
    return {'executed_compiles': len(modules), 'compile_seconds': rounded(sum(w.values())),
            'chain_seconds': rounded(seconds), 'chain_modules': len(path)}, path


def group_reasons(reasons, weights, path):
    groups, keys = {}, {}
    on_path = set(path or ())
    for module, reason in sorted(reasons.items()):
        seconds = (weights or {}).get(module, 0.0)
        for table, index in ((groups, tuple(reason.get(f) for f in GROUP_FIELDS)), (keys, reason.get('key') or 'none')):
            if index not in table:
                table[index] = ({f: reason.get(f) for f in GROUP_FIELDS} if table is groups else {})
                table[index].update(modules=0, seconds=0.0, chain_modules=0, chain_seconds=0.0)
            row = table[index]
            row['modules'] += 1
            row['seconds'] += seconds
            if module in on_path:
                row['chain_modules'] += 1
                row['chain_seconds'] += seconds
    for row in [*groups.values(), *keys.values()]:
        row['seconds'], row['chain_seconds'] = round(row['seconds'], 3), round(row['chain_seconds'], 3)
    rows = sorted(groups.values(), key=lambda r: (-r['seconds'], str(r['rule']), str(r['extension'])))
    return rows, dict(sorted(keys.items()))


def chain_keys(view, path):
    return {view.reasons[m]['key'] for m in path or () if m in view.reasons and view.reasons[m]['key']}


def plant_stale(runs):
    """In each run, the first arm with a compiled module whose fresh outputs differ from the base's: that module marked
    kept with the base's outputs."""
    planted = {}
    for run, phases in sorted(runs.items()):
        base = phases.get('base')
        fresh = next((phases[p] for p in sorted(phases) if p == 'fresh' or p.startswith('fresh-hb')), None)
        if base is None or fresh is None:
            continue
        base_out, fresh_out = base.json('outputs.json') or {}, fresh.json('outputs.json') or {}
        for name in sorted(p for p in phases if p.startswith('arm-')):
            arm = phases[name]
            records = parse_records(arm.text('decisions.jsonl') or '')
            view = PhaseRecords(records)
            stale = [m for m in sorted(view.compiled) if m in base_out and m in fresh_out
                     and any(base_out[m].get(k) != fresh_out[m].get(k) for k in COMPARED)]
            if not stale:
                continue
            module = stale[0]
            version = next(r['version'] for r in records if name_text(r['module']) == module)
            kept_records = [{'candidate': {'kind': 'trace'}, 'decision': 'keep', 'kind': 'attempt',
                             'module': module.split('.'), 'reason': None, 'site': None, 'version': version},
                            {'candidate': 'trace', 'kind': 'terminal', 'module': module.split('.'), 'result': 'kept',
                             'version': version}]
            if version >= SITE_FORMAT:
                kept_records[0]['verdictNs'], kept_records[1]['uncovered'] = 0, {}
            records = [r for r in records if name_text(r['module']) != module] + kept_records
            (arm.dir / 'decisions.jsonl').write_text(''.join(json.dumps(r) + '\n' for r in records))
            outputs = arm.json('outputs.json') or {}
            outputs[module] = base_out[module]
            (arm.dir / 'outputs.json').write_text(json.dumps(outputs))
            planted[run] = {'arm': name, 'module': module}
            break
    if not planted:
        raise Refusal('--plant-stale found no compiled module whose fresh outputs differ from the base\'s')
    return planted


def build_report(args, runs, planted):
    unknown, failures = [], []
    hb_asked = {}
    for spec in args.heartbeats or ():
        run, sep, value = spec.partition('=')
        if not sep or not value:
            raise Refusal(f'--heartbeats {spec!r} is not RUN=VALUE')
        hb_asked[run] = value
    exceptions = json.loads(Path(args.exceptions).read_text()) if args.exceptions else {}
    hb_named = heartbeat_exceptions(exceptions)
    out_named = {(e['module'], e['kind']): e['exception'] for e in exceptions.get('outputs', ())}
    report = {'runs': {}, 'keys': {}}
    arms_of = {}
    read_whole = keys_list(args.read_whole)
    for run, phases in sorted(runs.items()):
        R, arms_of[run] = analyze_run(run, phases, hb_asked.get(run), hb_named, out_named, read_whole,
                                      args.before_stand_in, unknown, failures)
        if run in planted:
            R['planted'] = planted[run]
        report['runs'][run] = R
    report['keys'] = gains(args, arms_of, report['runs'], unknown)
    report['unknown'], report['failures'] = unknown, failures
    report['exit'] = 1 if failures else 3 if unknown else 0
    return report


def analyze_run(run, phases, hb_value, hb_named, out_named, read_whole, stand_in, unknown, failures):
    first = sorted(phases.values(), key=lambda p: (p.name.startswith('overhead-'), p.name))[0]
    R = {'base': first.identity.get('base'), 'head': first.identity.get('head'),
         'toolchain': first.result.get('toolchain'), 'patch': first.identity.get('patch'),
         'targets': first.result.get('targets'), 'base_targets': first.result.get('base_targets'),
         'lean_githash': {p.name: p.result.get('lean_githash') for p in phases.values() if 'lean_githash' in p.result}}
    machines = {p.name: p.result.get('machine') or {} for p in phases.values() if p.name != 'seconds'}
    R['machines'] = machines
    kinds = {(m.get('type'), m.get('cpu_model')) for m in machines.values()}
    if len(kinds) == 1 and UNKNOWN not in next(iter(kinds)):
        machine_type, cpu_model = next(iter(kinds))
        R['machine'] = {'type': machine_type, 'cpu_model': cpu_model}
    else:
        R['machine'] = UNKNOWN
        unknown.append(f'{run}: its phases ran on machines {sorted(map(str, kinds))}')
    # the overhead pair's count is checked as a pair (overhead)
    jobs = {p.name: (p.result.get('build_jobs') or {}).get('jobs') for p in phases.values()
            if p.name != 'seconds' and not p.name.startswith('overhead-')}
    R['build_jobs'] = jobs
    if jobs and (None in jobs.values() or len(set(jobs.values())) > 1):
        unknown.append(f'{run}: its phases ran Lake with {jobs} commands at once, not one recorded count')
    fresh_names = sorted(p for p in phases if p == 'fresh' or p.startswith('fresh-hb'))
    if hb_value:
        fresh_name = fresh_phase(hb_value)
    elif 'fresh' in phases or len(fresh_names) != 1:
        fresh_name = 'fresh'
    else:
        fresh_name = fresh_names[0]
    missing = [p for p in ('base', fresh_name, 'seconds', 'arm-all') if p not in phases]
    R['missing_phases'] = missing
    unknown += [f'{run}: no {p} phase' for p in missing]

    def records(name):
        if name not in phases:
            return None
        text = phases[name].text('decisions.jsonl')
        if text is None:
            raise Refusal(f'{run} {name}: no decisions.jsonl')
        return read_phase(text)

    base, fresh = records('base'), records(fresh_name)
    R['uncovered'] = {}
    for name, view in (('base', base), ('fresh', fresh)):
        R['uncovered'][name] = UNKNOWN if view is None else view.uncovered
        note_uncovered(run, name, R['uncovered'][name], unknown, failures)
    fresh_phase_ = phases.get(fresh_name)
    imports = None
    if fresh_phase_ is not None:
        imports = {m: i for m, (_, i) in read_module_times(fresh_phase_.text('module-times.tsv') or '').items()}
    seconds = None
    if 'seconds' in phases:
        stored = phases['seconds'].json('seconds.json')
        if stored is None:
            raise Refusal(f'{run} seconds: no seconds.json')
        seconds = stored['seconds']
    fresh_outputs = (fresh_phase_.json('outputs.json') or {}) if fresh_phase_ else None
    arms = {}
    R['arms'] = {}
    for name in sorted(p for p in phases if p.startswith('arm-')):
        phase = phases[name]
        view = records(name)
        after, path = figures(sorted(view.compiled), seconds, imports)
        after['executed_verdicts'] = view.attempts
        after['verdict_seconds'] = UNKNOWN if view.verdict_ns == UNKNOWN else round(view.verdict_ns / 1e9, 3)
        after = {k: after[k] for k in ('executed_compiles', 'compile_seconds', 'executed_verdicts', 'verdict_seconds',
                                       'chain_seconds', 'chain_modules')}
        if UNKNOWN in after.values():
            unknown.append(f'{run} {name}: figures {sorted(k for k, v in after.items() if v == UNKNOWN)} are UNKNOWN')
        if fresh is None:
            checked = dict.fromkeys(('kept_compared', 'kept_outputs_differ', 'kept_records_differ_only',
                                     'kept_missing_from_a_side', 'differ', 'missing'), UNKNOWN)
            named = []
        else:
            checked, named = control(view.kept, phase.json('outputs.json') or {}, fresh_outputs, fresh.compiled,
                                     out_named)
            if checked['differ'] or checked['missing']:
                failures.append(f'{run} {name}: kept modules differ from their fresh compile or are missing: '
                                f'{[d["module"] for d in checked["differ"]] + checked["missing"]}')
        rows, keys = group_reasons(view.reasons, seconds, path)
        note_uncovered(run, name, view.uncovered, unknown, failures)
        arms[name] = (view, path, after)
        R['arms'][name] = {
            'keys_off': phase.result.get('keys_off'), 'keys_off_readback': phase.result.get('keys_off_readback'),
            'keys_off_added': phase.result.get('keys_off_added'), 'after': after, 'control': checked,
            'control_exceptions': named, 'reasons': rows, 'keys': keys, 'uncovered': view.uncovered,
            'compiled': sorted(view.compiled), 'kept': sorted(view.kept), 'chain': path if path is not None else UNKNOWN}
    all_keys = arms.get('arm-all')
    if all_keys is not None:
        R['before'] = figures(sorted(all_keys[0].modules - all_keys[0].reused), seconds, imports)[0]
    else:
        R['before'] = dict.fromkeys(('executed_compiles', 'compile_seconds', 'chain_seconds', 'chain_modules'), UNKNOWN)
    if UNKNOWN in R['before'].values():
        unknown.append(f'{run}: the before figures are UNKNOWN')
    R['serves'] = {}
    for name, (view, path, _) in arms.items():
        keys = name[len('arm-'):].split('+')
        if name != 'arm-all' and len(keys) == 1:
            R['serves'][keys[0]] = UNKNOWN if path is None else keys[0] in chain_keys(view, path)
    # A key the reading measures is `built` where it is on the chain of the arm with all of them read whole, which
    # decides as the release before them did, so none is applied before it is built; any other key on the all-keys
    # arm's.
    whole = arm_phase(read_whole) if read_whole else None
    if whole and whole not in arms:
        unknown.append(f'{run}: no {whole} phase, so built is UNKNOWN for {", ".join(read_whole)}')
    R['built'], R['built_from'] = {}, {}
    for key in KNOWN_KEYS:
        name = whole if key in read_whole else 'arm-all'
        arm = arms.get(name)
        R['built_from'][key] = name
        R['built'][key] = UNKNOWN if arm is None or arm[1] is None else key in chain_keys(arm[0], arm[1])
    R['heartbeats'] = None
    asked = hb_value or (fresh_phase_.result.get('heartbeats_asked') if fresh_phase_ else None)
    if asked:
        stored = fresh_phase_.json('heartbeats.json') if fresh_phase_ else None
        if stored is None or stored.get('format') != HB_FORMAT:
            R['heartbeats'] = UNKNOWN
            unknown.append(f'{run}: heartbeats {asked} were asked for and ' + (
                'no comparison is stored' if stored is None else f'its heartbeats.json is not of format {HB_FORMAT}'))
        else:
            check = hb_check(None, stored['values'], hb_named)
            failures += [f'{run}: {line}' for line in check.pop('failures')]
            unknown += [f'{run}: {line}' for line in check.pop('unknown')]
            R['heartbeats'] = {'asked': asked, 'modules': stored['modules'], 'added': stored['added'],
                               'extended': stored['extended'], 'scope': HB_REPORT_SCOPE, **check}
    R['overhead'] = overhead(run, phases, stand_in, unknown)
    return R, arms


def note_uncovered(run, name, uncovered, unknown, failures):
    if uncovered == UNKNOWN:
        unknown.append(f'{run} {name}: a terminal record without uncovered')
    elif uncovered:
        failures.append(f'{run} {name}: uncovered {uncovered}')


def overhead(run, phases, stand_in, unknown):
    """The two overhead phases' total compile seconds and their ratio, with the before phase's toolchain and what it
    stands in for (--before-stand-in)."""
    names = ('overhead-before', 'overhead-head')
    if not any(n in phases for n in names):
        return None
    if not all(n in phases for n in names):
        unknown.append(f'{run}: only one overhead phase is stored')
        return UNKNOWN
    if phases['overhead-before'].identity.get('pair') != phases['overhead-head'].identity.get('toolchain_sha256'):
        unknown.append(f'{run}: overhead-before was not built as the pair of this overhead-head')
        return UNKNOWN
    jobs = [(phases[n].result.get('build_jobs') or {}).get('jobs') for n in names]
    if None in jobs or jobs[0] != jobs[1]:
        unknown.append(f'{run}: the overhead pair ran Lake with {jobs[0]} and {jobs[1]} commands at once, not one '
                       'recorded count')
        return UNKNOWN
    before, head = (sum(ms for ms, _ in read_module_times(phases[n].text('module-times.tsv') or '').values()) / 1000
                    for n in names)
    if not before:
        unknown.append(f'{run}: overhead-before compiled nothing')
        return UNKNOWN
    ratio = round(head / before, 4)
    return {'before_seconds': round(before, 3), 'head_seconds': round(head, 3), 'ratio': ratio,
            'within_1_05': ratio <= 1.05, 'build_jobs': jobs[0],
            'before_toolchain': {**phases['overhead-before'].result.get('toolchain', {}), 'stand_in_for': stand_in}}


def gains(args, arms_of, runs_report, unknown):
    """Per measured key (a run's single-key arm): its arm against the all-keys arm on each run, the deciding runs, the
    summed gain and whether it passes."""
    listed = [r for r in (args.pr_runs, args.push_runs, args.mq_runs) if r]
    split = lambda text: [r for r in (text or '').split(',') if r]  # noqa: E731
    pr_runs = split(args.pr_runs) if listed else sorted(arms_of)
    push_runs, mq_runs = split(args.push_runs), split(args.mq_runs)
    second_round = keys_list(args.second_round)
    measured = sorted({name[len('arm-'):] for arms in arms_of.values() for name in arms
                       if name != 'arm-all' and '+' not in name})
    out = {}
    for key in measured:
        per_run, missing = {}, []
        for run, arms in sorted(arms_of.items()):
            mine, every = arms.get(f'arm-{key}'), arms.get('arm-all')
            if mine is None or every is None or mine[1] is None or every[1] is None:
                missing.append(run)
                continue
            key_chain, all_chain = mine[2]['chain_seconds'], every[2]['chain_seconds']
            same = mine[0].compiled == every[0].compiled
            per_run[run] = {'key_chain_seconds': key_chain, 'all_chain_seconds': all_chain,
                            'shortening': 0.0 if same else round(key_chain - all_chain, 3), 'same_modules': same,
                            'longer': not same and all_chain > key_chain,
                            'kept_by_all': [m for m in mine[1] if m in every[0].kept],
                            'serves': runs_report[run]['serves'].get(key)}
        serving = [r for r in per_run if per_run[r]['serves'] is True]
        deciding = [r for r in pr_runs if r in serving]
        if key in second_round:
            deciding += [r for r in push_runs if r in serving]
        if not deciding:
            deciding = [r for r in mq_runs if r in serving]
        summed = [r for r in deciding if not per_run[r]['same_modules']]
        gain = round(sum((per_run[r]['shortening'] for r in summed), 0.0), 3)
        passed = gain > 0 and not any(row['longer'] for row in per_run.values())
        if missing:
            unknown.append(f'key {key}: no arm-{key} or arm-all chain on runs {missing}')
            passed = UNKNOWN
        out[key] = {'runs': per_run, 'deciding_runs': deciding, 'summed_runs': summed, 'gain': gain, 'pass': passed,
                    'missing_runs': missing}
    return out


def cmd_report(args):
    roots = [Path(w) for w in args.work]
    with tempfile.TemporaryDirectory(prefix='usage-cutoff-chain-') as scratch:
        planted = {}
        if args.plant_stale:
            copies = []
            for i, root in enumerate(roots):
                full = root.resolve()
                copy = Path(scratch) / str(i) / full.relative_to(full.anchor)
                shutil.copytree(root, copy, ignore=shutil.ignore_patterns('workspace.tar.zst', 'records.tar.zst'))
                copies.append(copy)
            roots = copies
            runs = load_runs(roots)
            planted = plant_stale(runs)
        runs = load_runs(roots)
        if not runs:
            raise Refusal(f'no stored phase under {", ".join(args.work)}')
        report = build_report(args, runs, planted)
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(report, indent=2, sort_keys=True))
    for line in report['failures']:
        print(f'FAIL: {line}')
    for line in report['unknown']:
        print(f'UNKNOWN: {line}')
    print(f'report: {out} (exit {report["exit"]})')
    return report['exit']


# ---------------------------------------------------------------------------------------------------------------------
# gate-run

def strip_comments(text):
    out, i, depth = [], 0, 0
    while i < len(text):
        if text.startswith('/-', i):
            depth, i = depth + 1, i + 2
        elif depth and text.startswith('-/', i):
            depth, i = depth - 1, i + 2
        elif depth:
            i += 1
        elif text.startswith('--', i):
            end = text.find('\n', i)
            i = len(text) if end < 0 else end
        else:
            out.append(text[i])
            i += 1
    return ''.join(out)


def read_header(text):
    """Whether a source is a module-system file, and the modules its header imports."""
    tokens = strip_comments(text).split()
    i, is_module, imports = 0, False, []
    if tokens[i:i + 1] == ['module']:
        is_module, i = True, i + 1
    if tokens[i:i + 1] == ['prelude']:
        i += 1
    while i < len(tokens):
        j = i
        while j < len(tokens) and tokens[j] in ('public', 'private', 'meta'):
            j += 1
        if tokens[j:j + 1] != ['import']:
            break
        j += 1
        if tokens[j:j + 1] == ['all']:
            j += 1
        if j >= len(tokens):
            break
        imports.append(tokens[j])
        i = j + 1
    return is_module, imports


def scan_headers(tree):
    headers = {}
    for path in sorted(Path(tree).rglob('*.lean')):
        rel = path.relative_to(tree)
        if any(part.startswith('.') for part in rel.parts):
            continue
        headers['.'.join(rel.with_suffix('').parts)] = read_header(path.read_text(errors='replace'))
    return headers


class Verdict:
    def __init__(self, decision, reason=None):
        self.decision, self.reason = decision, reason


def gate_site_key(reason):
    """site_key of a gate line's reason, where a cause only the gate writes maps by GATE_CAUSES."""
    row = (reason['rule'], reason['cause'])
    return GATE_CAUSES[row] if row in GATE_CAUSES else site_key(reason)


def read_gate_verdicts(text):
    """{module: Verdict or None (no line)} of a gate run's usage-verdicts.jsonl, or of measure.py's {module: line}."""
    try:
        whole = json.loads(text)
    except ValueError:
        whole = None
    out = {}
    if isinstance(whole, dict) and 'kind' not in whole and all(v is None or isinstance(v, str) for v in whole.values()):
        for module, line in whole.items():
            if line is None:
                out[module] = None
            elif line == 'keep':
                out[module] = Verdict('keep')
            elif line.startswith('compile: ') and line[len('compile: '):]:
                out[module] = Verdict('compile', read_reason_text(line[len('compile: '):]))
            else:
                raise Refusal(f'{module}: the verdict line {line!r} is neither keep nor compile: REASON')
        return out
    for record in parse_records(text, 'usage-verdicts'):
        module = name_text(record['module'])
        if record['kind'] != 'attempt':
            raise Refusal(f'{module}: a verdict line of kind {record["kind"]}')
        if record['version'] >= SITE_FORMAT and WRITER_MISSES_FIELD not in record:
            raise Refusal(f'{module}: a verdict line of format {record["version"]} without the writer\'s misses '
                          f'({WRITER_MISSES_FIELD})')
        if module in out:
            raise Refusal(f'{module}: two verdict lines')
        out[module] = Verdict(record['decision'],
                              reason_of(record, gate_site_key) if record['decision'] == 'compile' else None)
    return out


def read_attempts(text, source):
    """{module: Verdict} of each module's last attempt in decision records."""
    attempts = {}
    for record in parse_records(text, source):
        if record['kind'] == 'attempt':
            attempts[name_text(record['module'])] = Verdict(
                record['decision'], reason_of(record) if record['decision'] == 'compile' else None)
    return attempts


def key_closure_parts(gate, text):
    """Key each GATE_CLOSURE line of `gate` as Lake's own line of the closure part that its module's attempt names in
    `text`, Lake's decision records of the same run."""
    lake = read_attempts(text, 'closure parts')
    for module, mine in sorted(gate.items()):
        if mine is None or mine.decision != 'compile' or (mine.reason['rule'], mine.reason['cause']) != GATE_CLOSURE:
            continue
        theirs = lake.get(module)
        if theirs is None or theirs.decision != 'compile':
            what = 'has no attempt of it' if theirs is None else 'keeps it'
            raise Refusal(f'{module}: --closure-parts {what}, so it names no part of its closure')
        if theirs.reason['rule'] != 'closure-changed' or theirs.reason['cause'] not in CLOSURE_PARTS:
            raise Refusal(f'{module}: its --closure-parts attempt names {theirs.reason["rule"]} with cause '
                          f'{theirs.reason["cause"]!r}, not a part of its closure')
        mine.reason['key'] = theirs.reason['key']


def module_file_importers(headers):
    """The modules that are not module-system files and import one, directly or through other modules."""
    reaches = {}
    for root in headers:
        stack = [root]
        while stack:
            module = stack[-1]
            if module in reaches:
                stack.pop()
                continue
            imports = [i for i in headers[module][1] if i in headers]
            pending = [i for i in imports if i not in reaches]
            if pending:
                if any(p in stack for p in pending):
                    raise Refusal(f'an import cycle through {module}')
                stack.extend(pending)
                continue
            reaches[module] = any(headers[i][0] or reaches[i] for i in imports)
            stack.pop()
    return {m for m, r in reaches.items() if r and not headers[m][0]}


def compare_verdicts(gate, harness_text, headers, weights, path):
    harness = read_attempts(harness_text, 'harness decisions')
    importers = module_file_importers(headers)
    on_path = set(path)
    site_differs, disagree, compared = [], [], 0
    exceptions = {'no-entry': [], 'module-file-importer': []}
    for module in sorted(harness):
        mine, theirs = gate.get(module), harness[module]
        if mine is None:
            if theirs.decision == 'keep':
                exceptions['no-entry'].append(module)
            continue
        compared += 1
        if mine.decision != theirs.decision:
            if module in importers:
                exceptions['module-file-importer'].append(module)
            else:
                disagree.append({'module': module, 'gate': mine.decision, 'harness': theirs.decision})
        elif mine.decision == 'compile' and any(mine.reason.get(f) != theirs.reason.get(f) for f in GROUP_FIELDS):
            site_differs.append(module)
    return {'compared': compared, 'site_differs': site_differs, 'disagree': disagree,
            'exceptions': {name: {'modules': ms, 'count': len(ms),
                                  'path_seconds': round(sum(weights.get(m, 0.0) for m in ms if m in on_path), 3)}
                           for name, ms in exceptions.items()}}


def gate_verdicts_text(path):
    """The verdict lines of a gate run: a usage-verdicts.jsonl or measure.py output file, or the run's
    buck2-gate-verdict-<attempt> artifact (a directory or its zip), whose usage-verdicts.jsonl the gate engine writes
    only when the candidate build read the lookup's entries. A run with no such file is not read: it refuses, since
    reading it as no keeps would count every module as compiled."""
    name = 'usage-verdicts.jsonl'
    unread = f'{path} holds no {name}: the run\'s candidate build did not read the lookup\'s entries, so it is not read'
    if path.is_dir():
        if not (path / name).is_file():
            raise Refusal(unread)
        return (path / name).read_text()
    if not path.is_file():
        raise Refusal(f'--verdicts {path}: no such file or directory')
    if zipfile.is_zipfile(path):
        with zipfile.ZipFile(path) as z:
            members = [m for m in z.namelist() if m == name or m.endswith('/' + name)]
            if len(members) != 1:
                raise Refusal(unread if not members else f'{path} holds {len(members)} files named {name}')
            return z.read(members[0]).decode()
    return path.read_text()


def cmd_gate_run(args):
    """One gate run: its compiled modules by reason and its critical path, over the head's import headers."""
    sources = Sources(args)
    sources.require([args.head])
    with tempfile.TemporaryDirectory(prefix='usage-cutoff-chain-') as scratch:
        work = Path(args.work).resolve() if args.work else Path(scratch)
        tree = work / 'gate-tree'
        reset_dir(tree)
        sources.extract(args.head, tree, work)
        headers = scan_headers(tree)
        executed, whatran_modules = read_whatran(fetch(args.whatran, work).read_text())
    gate = read_gate_verdicts(gate_verdicts_text(Path(args.verdicts)))
    if args.closure_parts:
        key_closure_parts(gate, Path(args.closure_parts).read_text())
    judged = set(gate) | whatran_modules
    compiled = {m for m in judged if gate.get(m) is None or gate[m].decision == 'compile'}
    kept = judged - compiled
    weights = {m: executed.get(m, 0.0) for m in compiled}
    imports = {m: [i for i in imps if i in headers] for m, (_, imps) in headers.items()}
    seconds, path = chain(imports, weights)
    reasons = {m: gate[m].reason if gate.get(m) is not None else pseudo_reason('noVerdict') for m in compiled}
    rows, keys = group_reasons(reasons, weights, path)
    out = {'head': args.head, 'modules': sorted(judged), 'compiled': sorted(compiled), 'kept': sorted(kept),
           'path': path, 'chain_seconds': round(seconds, 3), 'reasons': rows, 'keys': keys,
           'imports': {m: sorted(i) for m, i in sorted(imports.items())},
           'module_files': sorted(m for m, (is_module, _) in headers.items() if is_module)}
    code = 0
    if args.compare:
        out['comparison'] = compare_verdicts(gate, Path(args.compare).read_text(), headers, weights, path)
        code = 1 if out['comparison']['disagree'] else 0
    Path(args.out).write_text(json.dumps(out, indent=2, sort_keys=True))
    print(f'gate-run: {args.out}: path {seconds:.1f}s over {len(path)} modules (exit {code})')
    return code


# ---------------------------------------------------------------------------------------------------------------------
# agree: one module's verdict in a stored arm against the step-1 replay's

# The replay ported here: LINUX-2693 step 1's analysis/replay.py (gs://theorem-build-io/out/linux/linux-2693/
# step1meas-Xwst9Q/analysis/replay.py), its rule sets `today` and `b1` (b2 is b1 with every instance change kept
# conflicting), read over the run's stored records in place of its packs, head import graph and reasons log.
REPLAY_SHA256 = '66cba4b919e3db673e6a0ec8ba8b44fd07517bc45cc153c48f6d98618610925b'
REPLAY_RULES = {
    'closure': ('closure-changed', 'closure-edge'), 'noskip': ('noskip',), 'extra': ('extra-changed',),
    'resolvedAll': ('resolved-changed',), 'found': ('read-by-name',), 'header': ('read-header',),
    'decl': ('read-decl-entry',), 'module': ('read-module-entries',), 'foundAll': ('read-all',),
    'state': ('read-states',), 'scope': ('read-scopes',), 'instances': ('read-instances',), 'used': ('used-constant',),
}
# replay.py's SKEXT: the extensions whose additions of entries under a constant new at head rule b1 keeps
REPLAY_SKEXT = ('Lean.Meta.simpExtension', 'Lean.Meta.Grind.grindExt', INSTANCE_EXTENSION)
# The rules a module compiles at for its own inputs, which the replay takes as given (its `own inputs` group)
OWN_INPUT_RULES = ('binding', 'modsys', 'usage-record', 'ineligible', 'noVerdict', 'keepRejected')


def usage_name_text(value):
    """A name of a `.usage` record as dotted text: name_text's, and '' for the anonymous name `[]` (the root namespace
    of a scope), as replay.py reads it."""
    return '' if value == [] else name_text(value)


def replay_extract(u):
    """replay.py's `extract` of one `.usage` JSON object."""
    nm = usage_name_text
    provides = u.get('provides') or [[], []]
    return {
        'closure': u.get('closure'), 'moduleDigest': u.get('moduleDigest'), 'providesDigest': u.get('providesDigest'),
        'provides': sorted({nm(n) for part in provides for n in part}),
        'own': {nm(c): x for c, x in u.get('own', [])}, 'ownTheorems': {nm(c): x for c, x in u.get('ownTheorems', [])},
        'headerDigest': u.get('headerDigest'),
        'extDecls': {(nm(r[0]), nm(r[1])): r[2] for r in u.get('extDecls', [])},
        'extMods': {nm(r[0]): r[1] for r in u.get('extMods', [])},
        'extInsts': {nm(r[0]): r[1] for r in u.get('extInsts', [])},
        'extScopes': {(nm(r[0]), nm(r[1])): r[2] for r in u.get('extScopes', [])},
        'importedClosures': [(nm(a), x) for a, x in u.get('importedClosures', [])],
        'importedDigests': [(nm(r[0]), r[1]) for r in u.get('importedDigests', [])],
        'noskip': u.get('noskip'), 'resolvedAll': u.get('resolvedAll'),
        'found': [(nm(r[0]), nm(r[1])) for r in u.get('found', [])],
        'foundAll': u.get('foundAll') is not None,
        'readHeaders': [nm(r[0]) for r in u.get('readHeaders', [])],
        'readDecls': [(nm(r[0]), nm(r[1]), nm(r[2])) for r in u.get('readDecls', [])],
        'readModules': [(nm(r[0]), nm(r[1])) for r in u.get('readModules', [])],
        'readStates': [nm(r[0]) for r in u.get('readStates', [])],
        'readScopes': [(nm(r[0]), nm(r[1])) for r in u.get('readScopes', [])],
        'readInstances': [nm(r[0]) for r in u.get('readInstances', [])],
        'used': [(nm(m), [(nm(c), x) for c, x in cs]) for m, cs in u.get('used', [])],
    }


def replay_diff(b, h):
    """replay.py's `diff`: what changed between a module's base and head records."""
    ch = {'closure': b['closure'] != h['closure'], 'moduleDigest': b['moduleDigest'] != h['moduleDigest'],
          'providesDigest': b['providesDigest'] != h['providesDigest'], 'header': b['headerDigest'] != h['headerDigest'],
          'ownTheorems': b['ownTheorems'] != h['ownTheorems']}
    for field in ('extMods', 'extInsts', 'extScopes'):
        ch[field] = {k for k in b[field].keys() | h[field].keys() if b[field].get(k) != h[field].get(k)}
    entries = {}
    for k in b['extDecls'].keys() | h['extDecls'].keys():
        if b['extDecls'].get(k) != h['extDecls'].get(k):
            entries.setdefault(k[0], []).append(
                (k[1], 'added' if k not in b['extDecls'] else 'removed' if k not in h['extDecls'] else 'changed'))
    ch['entries'] = entries
    return ch


class Replay:
    """replay.py's model over one run's records: each module decided in import order against the current record of
    each module it names (head's where the replay rebuilt that module, else base's), the seeds rebuilt for their own
    inputs. {module: [] (kept) or [(kind, what)]} in `why`."""

    def __init__(self, base, head, imports, seeds, rule):
        self.base, self.head, self.imports, self.rule = base, head, imports, rule
        self.changes = {m: replay_diff(base[m], head[m]) for m in base.keys() & head.keys()}
        old = {c for m in base for c in base[m]['own']}
        self.new_consts = {c for m in head for c in head[m]['own'] if c not in old}
        self.closures, self.rebuilt, self.why = {}, set(), {}
        order = []
        chain_order(imports, order)
        for m in order:
            self.why[m] = [('own inputs', m)] if m in seeds else self.conflicts(m)
            if self.why[m]:
                self.rebuilt.add(m)

    def closure_of(self, m):
        if m not in self.closures:
            acc = set()
            for i in self.imports.get(m, ()):
                acc |= {i} | self.closure_of(i)
            self.closures[m] = acc
        return self.closures[m]

    def new_only(self, m, ext):
        entries = self.changes[m]['entries'].get(ext, [])
        new = lambda n: any('.'.join(n.split('.')[:i]) in self.new_consts for i in range(1, n.count('.') + 1))  # noqa
        return bool(entries) and all(kind == 'added' and new(n) for n, kind in entries)

    def conflicts(self, x):
        b = self.base.get(x)
        if b is None:
            return [('missing base record', x)]
        ch, head, base, rule = self.changes, self.head, self.base, self.rule
        live = lambda m: m in self.rebuilt and bool(ch.get(m))  # noqa: E731
        cl = [c for c in sorted(self.closure_of(x)) if live(c)]
        for i, digest in b['importedClosures']:
            if live(i) and head[i]['closure'] != digest:
                return [('closure', i)]
        if b['noskip']:
            return [('noskip', x)]
        for m, digest in b['importedDigests']:
            if live(m) and head[m]['moduleDigest'] != digest:
                return [('extra', m)]
        if b['resolvedAll']:
            hit = [c for c in cl if ch[c]['providesDigest']]
            if hit:
                return [('resolvedAll', hit[0])]
        for m, n in b['found']:
            if live(m) and (base[m]['own'].get(n) != head[m]['own'].get(n)
                            or base[m]['ownTheorems'].get(n) != head[m]['ownTheorems'].get(n)):
                return [('found', n)]
        for m in b['readHeaders']:
            if live(m) and ch[m]['header']:
                return [('header', m)]
        for ext, m, n in b['readDecls']:
            if live(m) and base[m]['extDecls'].get((ext, n)) != head[m]['extDecls'].get((ext, n)):
                return [('decl', ext)]
        for ext, m in b['readModules']:
            if live(m) and ext in ch[m]['extMods']:
                return [('module', ext)]
        if b['foundAll'] and any(ch[c]['moduleDigest'] or ch[c]['ownTheorems'] for c in cl):
            return [('foundAll', x)]
        for ext in b['readStates']:
            if any(ext in ch[c]['extMods'] and not (rule == 'b1' and ext in REPLAY_SKEXT and self.new_only(c, ext))
                   for c in cl):
                return [('state', ext)]
        for ext, ns in b['readScopes']:
            if any((ext, ns) in ch[c]['extScopes'] for c in cl):
                return [('scope', ext)]
        for cls in b['readInstances']:
            if any(cls in ch[c]['extInsts'] and not (rule == 'b1' and self.new_only(c, INSTANCE_EXTENSION))
                   for c in cl):
                return [('instances', cls)]
        for m, consts in b['used']:
            if live(m) and any(head[m]['own'].get(c) != digest for c, digest in consts):
                return [('used', m)]
        return []


def chain_order(imports, order):
    """`imports`' modules, each after its imports (the order `chain` walks)."""
    state = {}
    for root in sorted(imports):
        stack = [] if root in state else [(root, iter(sorted(imports[root])))]
        state.setdefault(root, 1)
        while stack:
            module, rest = stack[-1]
            for i in rest:
                if i in imports and i not in state:
                    state[i] = 1
                    stack.append((i, iter(sorted(imports[i]))))
                    break
            else:
                state[module] = 2
                order.append(module)
                stack.pop()


def replay_reason(kind, what):
    """The decide reason a replay conflict stands for, mapped by the cause table."""
    if kind == 'own inputs':
        return {**pseudo_reason('binding'), 'key': None}
    rule = REPLAY_RULES[kind][0]
    reason = {**pseudo_reason(rule), 'extension': what if kind in ('state', 'decl', 'module', 'scope') else
              INSTANCE_EXTENSION if kind == 'instances' else None}
    reason['key'] = site_key(reason)
    return reason


def verdicts_agree(arm_reason, replay_why):
    """Both keep, or both compile: at reasons the cause table maps to the same key where both name one, else at the
    same rule (the replay's records cannot name every key, such as a used constant's part)."""
    if arm_reason is None or not replay_why:
        return arm_reason is None and not replay_why
    kind, what = replay_why[0]
    if kind == 'own inputs':
        return arm_reason['rule'] in OWN_INPUT_RULES
    theirs = replay_reason(kind, what)
    if arm_reason.get('key') and theirs['key']:
        return arm_reason['key'] == theirs['key']
    return arm_reason['rule'] in REPLAY_RULES[kind]


def cmd_agree(args):
    if file_sha256(Path(args.replay) / 'replay.py') != REPLAY_SHA256:
        raise Refusal(f'{args.replay}/replay.py is not the replay this harness ports (SHA-256 {REPLAY_SHA256})')
    runs = load_runs([args.work])
    if len(runs) != 1:
        raise Refusal(f'{args.work} holds {len(runs)} runs, not one')
    (run, phases), = runs.items()
    fresh_name = next((p for p in sorted(phases) if p == 'fresh' or p.startswith('fresh-hb')), None)
    if 'base' not in phases or fresh_name is None or args.arm not in phases:
        raise Refusal(f'{run}: agree needs the stored base, fresh and {args.arm} phases')
    for name in ('base', fresh_name):
        if not (phases[name].dir / 'records.tar.zst').is_file():
            raise Refusal(f'{run} {name}: no records.tar.zst')
    imports = {m: i for m, (_, i) in read_module_times(phases[fresh_name].text('module-times.tsv') or '').items()}
    if args.module not in imports:
        raise Refusal(f'{args.module} is not a module of the fresh build\'s import graph')
    # The replay's verdict on a module reads only that module and its import closure, so the rest of the run's records
    # (which do not fit in memory on a real run) is never loaded.
    closure, stack = set(), [args.module]
    while stack:
        m = stack.pop()
        if m not in closure and m in imports:
            closure.add(m)
            stack += imports[m]
    base = usages_from_records(phases['base'].dir / 'records.tar.zst', closure, replay_extract)
    head = usages_from_records(phases[fresh_name].dir / 'records.tar.zst', closure, replay_extract)
    arm = read_phase(phases[args.arm].text('decisions.jsonl') or '')
    if args.module not in arm.modules:
        raise Refusal(f'{run} {args.arm} decided nothing for {args.module}')
    seeds = {m for m, r in arm.reasons.items() if r['rule'] in OWN_INPUT_RULES}
    replay = Replay(base, head, {m: [i for i in imports[m] if i in closure] for m in closure}, seeds, args.rule)
    mine = arm.reasons.get(args.module)
    theirs = replay.why[args.module]
    same = verdicts_agree(mine, theirs)
    print(json.dumps({'run': run, 'arm': args.arm, 'module': args.module, 'rule': args.rule,
                      'harness': 'keep' if mine is None else {k: mine.get(k) for k in GROUP_FIELDS},
                      'replay': 'keep' if not theirs else
                      {'kind': theirs[0][0], 'what': theirs[0][1], **{
                          k: v for k, v in replay_reason(*theirs[0]).items() if k in ('rule', 'extension', 'key')}},
                      'agree': same}, indent=1, sort_keys=True))
    return 0 if same else 1


# ---------------------------------------------------------------------------------------------------------------------
# forkhb and hbcheck: c-heartbeats' fork half, and the check over both halves

# The repository's tests directory: tests/elab, and the build's tests/with_stage1_test_env.sh
TESTS_DIR = Path(__file__).resolve().parent.parent / 'tests'
# One compile of a tests/elab file as tests/elab/run_test.sh compiles it (its .init.sh, .before.sh and .after.sh
# included), plus -o, -DElab.async=false and hb_usage_option's last argument, under LEAN_HEARTBEAT_REPORT=1, in `elab`
# (tests/elab or a copy of it). Run by tests/with_stage1_test_env.sh, which sources tests/util.sh and so its `set -e`.
ELAB_COMPILE = '''cd {elab}
f={test}
source_init "$f"
run_before "$f"
code=0
LEAN_HEARTBEAT_REPORT=1 lean --root=.. -DprintMessageEndPos=true -Dlinter.all=false -DElab.inServer=true \\
  -Dcompiler.postponeCompile=false "${{TEST_LEAN_ARGS[@]}}" "$f" -o {olean} -DElab.async=false{usage} || code=$?
run_after "$f"
exit "$code"
'''


# c-heartbeats' forced reservation failure: the fork tests it compiles (simprocEval2 and simprocEval4, whose 3:0 the
# old fallback moved past its bound before the writer recorded no closure parts of direct imports), and each half's
# environment, set on both sides of each compile (with recording off it changes nothing, as the reservation runs at
# startup either way): the recorder heap's reservation forced to fail (2^62 bytes, past every user address space, so
# mmap answers ENOMEM) and, in the fallback half, whose figures are reported, recording kept on the compile's heap
# after that failure, as before the recorder heap
HB_FORCED_TESTS = ('heartbeatReportProbe.lean', 'simprocEval2.lean', 'simprocEval4.lean')
# c-heartbeats' compile-heap plant: with LEAN_USAGE_HEAP_COMPILE_HEAP_TEST on both sides, the recorders allocate on the
# compile's heap and keep the compile's objects, the fault the heartbeat rule exists to catch; its files are those where
# it moves commands past their bounds, but moduleUsageReads, whose first compile fails alone
HB_HEAP_PLANT_TESTS = tuple(f'{name}.lean' for name in (
    'heartbeatReportProbe', 'simpSInt', 'simpUnusedArgs', 'simpLoopProtection', 'simprocEval1', 'simpIfPre',
    'simpLetFunIssue', 'simpDiag', 'simpAutoUnfold', 'unfoldr', 'simpZetaFalse', 'unfoldLemma', 'grind_cat2',
    'grind_hom_uint64', 'grind_field_panic', 'grind_ite', 'grind_ite_unused_match', 'grind_ite_trace', 'grind_hom_attr',
    'grind_hom_pred_attr', 'grind_11086', 'grind_hyper_ex', 'grind_list', 'grind_12246', 'grind_canon_bug',
    'grind_getLast_dropLast', 'grind_alphaShare_builder', 'moduleUsageCensus', 'moduleUsageResolved', 'discrTreeOps',
    'instantiateMVarsShadow', 'instantiateMVarsCrossScope', 'instantiateMVarsSharing', 'sealedDataCensus'))
HB_FORCED_ENV = {'built': {'LEAN_USAGE_HEAP_RESERVE_TEST': str(1 << 62)},
                 'fallback': {'LEAN_USAGE_HEAP_RESERVE_TEST': str(1 << 62),
                              'LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST': '1'},
                 'compile_heap': {'LEAN_USAGE_HEAP_COMPILE_HEAP_TEST': '1'},
                 'pre_fix': {'LEAN_USAGE_HEAP_RESERVE_TEST': str(1 << 62), 'LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST': '1',
                             'LEAN_USAGE_HEAP_COMPILE_HEAP_TEST': '1'}}
HB_FORCED_HALVES = {'built': HB_FORCED_TESTS, 'fallback': HB_FORCED_TESTS, 'compile_heap': HB_HEAP_PLANT_TESTS,
                    'pre_fix': HB_HEAP_PLANT_TESTS}
# What a usage record written after that failure names in its `recorderHeapFailure` (errno 12 is ENOMEM)
HB_RESERVATION_FAILURE = 'recorder heap not reserved: 12'


def fork_test(test, scratch, env=None, elab=None):
    """One tests/elab file compiled in the stage1 test environment (ELAB_COMPILE) in `elab` (tests/elab by default)
    without and with --usage on hbschedule's schedule, with `env` added to both sides' environment: ('compared', its
    record with the seconds of its compiles and, with `env`, each compile with recording's `recorderHeapFailure`),
    ('skipped', None) where its first compile fails, or ('failed', why)."""
    elab = elab or TESTS_DIR / 'elab'
    texts = {'without': [], 'with': []}
    failures = []
    seconds, more = 0.0, 1
    while more:
        for i in range(len(texts['without']), len(texts['without']) + more):
            for side in ('without', 'with'):
                olean = scratch / test / f'{HB_SIDE_DIRS[side]}{i}' / 'M.olean'
                olean.parent.mkdir(parents=True)
                usage = ' ' + shlex.quote(hb_usage_option(olean.with_suffix('.usage'), side == 'with', '..'))
                script = olean.parent / 'compile.sh'
                script.write_text(ELAB_COMPILE.format(elab=shlex.quote(str(elab)), test=shlex.quote(test),
                                                      olean=shlex.quote(str(olean)), usage=usage))
                start = time.monotonic()
                proc = subprocess.run(['bash', str(TESTS_DIR / 'with_stage1_test_env.sh'), str(script)],
                                      capture_output=True, text=True, env={**os.environ, **env} if env else None)
                seconds += time.monotonic() - start
                if proc.returncode and i == 0 and side == 'without':
                    return 'skipped', None
                if proc.returncode:
                    return 'failed', f'compile {i + 1} {side} --usage exited {proc.returncode}: {proc.stdout[-500:]}' \
                        f'{proc.stderr[-500:]}'
                if not olean.with_suffix('.hbreport').is_file():
                    return 'failed', f'compile {i + 1} {side} --usage wrote no .hbreport'
                texts[side].append(olean.with_suffix('.hbreport').read_text())
                if env and side == 'with':
                    written = olean.with_suffix('.usage')
                    failures.append(json.loads(written.read_text()).get('recorderHeapFailure') if written.is_file()
                                    else None)
        record = hb_record(test[:-len('.lean')], texts['without'], texts['with'],
                           nonempty_file(scratch / test / f'{HB_SIDE_DIRS["with"]}0' / 'M.bodyreads'))
        more = hbschedule(record)
    if env:
        record['recorder_heap_failure'] = failures
    return 'compared', {**record, 'seconds': round(seconds, 3)}


def cmd_forkhb(args):
    """c-heartbeats' fork half: the listed tests/elab files and every heartbeatReport*.lean, each on hbschedule's
    schedule in the build's stage1 test environment (one file's compiles in turn, the files in parallel), and again,
    each in its environment of HB_FORCED_ENV, the files of the forced reservation failure's halves with
    --forced-reservation-failure, of the compile-heap plant with --compile-heap-plant and of the pre-fix recorder with
    --pre-fix-recorder (HB_FORCED_HALVES; with --pre-fix-recorder every half over the files of both lists), stored as
    --out's heartbeats.json where no compile after a file's first failed."""
    if (args.commit is None) != (args.sha256 is None):
        raise Refusal('--commit and --sha256 go together')
    if args.sha256 is not None and not re.fullmatch(r'[0-9a-f]{64}', args.sha256):
        raise Refusal('--sha256 is not a SHA-256')
    environment = TESTS_DIR / 'with_stage1_test_env.sh'
    lean = Path(args.stage1) / 'bin' / 'lean'
    if not os.access(lean, os.X_OK):
        raise Refusal(f'{args.stage1} holds no bin/lean')
    listed = read_targets([args.tests]) if args.tests.startswith('@') else [t for t in args.tests.split(',') if t]
    elab = TESTS_DIR / 'elab'
    tests = sorted(set(listed) | {path.name for path in elab.glob('heartbeatReport*.lean')})
    halves = (['built', 'fallback'] if args.forced_reservation_failure else []) + \
        (['compile_heap'] if args.compile_heap_plant else []) + (['pre_fix'] if args.pre_fix_recorder else [])
    both = sorted(set(HB_FORCED_TESTS) | set(HB_HEAP_PLANT_TESTS))
    forced_jobs = [(half, test) for half in halves
                   for test in (both if args.pre_fix_recorder else HB_FORCED_HALVES[half])]
    missing = [test for test in sorted(set(tests) | {test for _, test in forced_jobs}) if not (elab / test).is_file()]
    if missing:
        raise Refusal(f'{elab} holds no {", ".join(missing)}')
    with tempfile.TemporaryDirectory(prefix='forkhb-') as scratch:
        which = Path(scratch) / 'which-lean.sh'
        which.write_text('command -v lean\n')
        found = tool_output(['bash', str(environment), str(which)], os.environ, environment.name)
        if Path(found).resolve() != lean.resolve():
            raise Refusal(f'{environment.name} compiles with {found}, not {lean}')
        # A half compiles the same files as the others at the same time, and a test may write a file of a fixed name
        # beside itself (sealedDataCensus.tmp) and delete it: each half compiles in its own copy of tests/elab, named
        # `elab` so that `--root=..` names its modules as tests/elab does.
        copies = {half: Path(scratch) / f'tests-{half}' / 'elab' for half in halves}
        for copy in copies.values():
            shutil.copytree(elab, copy, symlinks=True)
        with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 1) as pool:
            results = list(pool.map(lambda test: (test, *fork_test(test, Path(scratch))), tests))
            forced_results = list(pool.map(lambda job: (job, *fork_test(job[1], Path(scratch) / job[0],
                                                                        HB_FORCED_ENV[job[0]], copies[job[0]])),
                                           forced_jobs))
        compared = [(test, record) for test, status, record in results if status == 'compared']
        skipped = [test for test, status, _ in results if status == 'skipped']
        failed = [(test, why) for test, status, why in results if status == 'failed']
        forced = {half: [] for half in halves} if forced_jobs else None
        for (half, test), status, record in forced_results:
            if status == 'compared':
                forced[half].append(record)
            else:
                failed.append((f'{test} ({half})', record or 'its first compile failed'))
        for test, why in failed:
            print(f'FAIL: {test}: {why}')
        stored = ''
        if not failed:
            path = Path(scratch) / 'heartbeats.json'
            path.write_text(json.dumps({'format': HB_FORMAT, 'fork_commit': args.commit,
                                        'toolchain_sha256': args.sha256, 'tests': [t for t, _ in compared],
                                        'skipped': skipped, 'values': [r for _, r in compared],
                                        **({'forced': forced} if forced else {})}, indent=1))
            open_store(str(args.out)).put_file('heartbeats.json', path)
            stored = f'; stored in {args.out}'
    print(f'forkhb: compared {len(compared)}, skipped {len(skipped)}, failed {len(failed)}{stored}')
    return 1 if failed else 0


def cmd_hbcheck(args):
    """c-heartbeats over the fork half's values (FORK-DIR: forkhb's --out) and a run's stored fresh phase (RUN-DIR)
    together, or over the fork half's alone, with the fork half's forced reservation failure (hb_forced), compile-heap
    plant (hb_heap_plant) and pre-fix recorder (hb_pre_fix); the figures beside them are reported and judge nothing."""
    fork = read_half(args.fork)
    run = read_half(args.run) if args.run else None
    if run is not None:
        same_half(fork, run, f'{args.fork} and {args.run}')
    exceptions = json.loads(Path(args.exceptions).read_text()) if args.exceptions else {}
    check = hb_check(fork['values'], run['values'] if run else [], heartbeat_exceptions(exceptions))
    check['forced'], forced_failures = hb_forced(fork.get('forced'))
    check['failures'] += forced_failures
    check['compile_heap'], heap_failures, heap_unknown = hb_heap_plant(fork.get('forced'))
    check['failures'] += heap_failures
    check['unknown'] += heap_unknown
    check['pre_fix'], pre_fix_failures, pre_fix_unknown = hb_pre_fix(fork.get('forced'))
    check['failures'] += pre_fix_failures
    check['unknown'] += pre_fix_unknown
    code = 1 if check['failures'] else 3 if check['unknown'] else 0
    if args.out:
        Path(args.out).write_text(json.dumps({'fork': args.fork, 'run': args.run, 'fork_commit': fork['fork_commit'],
                                              'toolchain_sha256': fork['toolchain_sha256'], **check},
                                             indent=1, sort_keys=True))
    for line in check['failures']:
        print(f'FAIL: {line}')
    for line in check['unknown']:
        print(f'UNKNOWN: {line}')
    test, plants, coverage = check['sign_test'], check['plants'], check['coverage']
    covered = coverage if coverage == UNKNOWN else ', '.join(
        f'{kind} {"none" if row is None else row}' for kind, row in coverage.items())

    def spread(dist, form):
        if dist['max'] is None:
            return 'none'
        return f'quartiles {", ".join(form(q) for q in dist["quartiles"])}, largest {form(dist["max"])}'

    def percent(share):
        return f'{share * 100:.3g}%'

    shifts = test['shifts']
    above = shifts['above_mark']
    planted = ', '.join(f'planted {name} {plant["result"]}' for name, plant in plants.items())
    print(f'hbcheck: {check["compared_modules"]} modules, {check["compared_commands"]} commands, {test["noisy"]} '
          f'noisy in {test["files"]} files; sign test over files n {test["n"]} k {test["k"]} p {test["p"]:.3g}: '
          f'{test["result"]}; file shifts: d {spread(shifts["d"], "{:g}".format)}; share '
          f'{spread(shifts["share"], percent)}; {above["files"]} of {above["of"]} files above '
          f'{percent(above["mark"])}; coverage {covered}; {planted}; forced reservation failure '
          f'{check["forced"]["result"]}; compile-heap plant {check["compile_heap"]["result"]}'
          f'; pre-fix recorder {check["pre_fix"]["result"]} (exit {code})')
    commands, agreement = check['figures']['commands'], check['figures']['agreement']
    share = 'none' if agreement['share'] is None else f'{agreement["share"]:.3g}'
    expected = 'none' if agreement['expected'] is None else f'{agreement["expected"]:.3g}'
    forced = check['forced']
    fallback = '' if 'fallback_unequal' not in forced else \
        f'; old fallback: {len(forced["fallback_unequal"])} rows but the controls past their bounds, control shifts ' \
        f'{sorted(set(forced["fallback_control_shifts"])) or "none"}'
    print(f'hbcheck figures, not judged: noisy commands n {commands["n"]} k {commands["k"]} p {commands["p"]:.3g}; '
          f'same-sign pairs {agreement["same_sign"]} of {agreement["pairs"]} ({share}, {expected} were shifts '
          f'independent); bound failures {len(check["figures"]["bound_failures"])}{fallback}')
    return code


# ---------------------------------------------------------------------------------------------------------------------
# render-job: script/usage-cutoff-chain-job.yaml filled, with this script staged under gs://theorem-build-io/in/

JOB_SIZES = {
    # kind: (CPU, memory, scratch, pod deadline in seconds, compute class). A run's Job runs all its phases in order,
    # within 16 hours. Its scratch is a one-arm pod's measured peak (282 GiB) plus a fifth, as a shared disk quota
    # bounds the volumes; a pod that needs more passes --scratch.
    'lean-usage-chain': ('4', '16Gi', '30Gi', 3600, 'spot'),
    'lean-usage-chain-run': ('32', '210Gi', '340Gi', 57600, 'default'),
}


def render_job(template, values):
    text = re.sub(r'@([A-Z][A-Z0-9_]*)@', lambda m: values[m.group(1)], template)
    left = re.findall(r'@[A-Z][A-Z0-9_]*@', text)
    if left:
        raise Refusal(f'the template keeps {left}')
    return text


def cmd_render_job(args):
    if not re.fullmatch(r'[a-z0-9-]{1,30}', args.name):
        raise Refusal(f'--name {args.name!r} is not 1 to 30 of a-z, 0-9 and -')
    script = Path(__file__).resolve()
    sha = file_sha256(script)
    obj = f'in/linux/LINUX-4034/harness/{sha}.py'
    if not args.no_stage:
        Gcs().upload('theorem-build-io', obj, script)
    cpu, memory, scratch, deadline, klass = JOB_SIZES[args.kind]
    deadline = args.deadline or deadline
    chain_args = json.dumps(args.args[1:] if args.args[:1] == ['--'] else args.args)
    if "'" in chain_args:
        raise Refusal('a harness argument holds a single quote, which the template quotes with')
    values = {
        'NAME': args.name, 'KIND': args.kind, 'SESSION': args.session, 'SESSION_TITLE': args.session_title,
        'CPU': args.cpu or cpu, 'MEMORY': args.memory or memory, 'SCRATCH': args.scratch or scratch,
        'DEADLINE': str(deadline), 'JOB_DEADLINE': str(deadline + 1800), 'CLASS': args.compute_class or klass,
        'SCRIPT_OBJ': obj, 'SCRIPT_SHA256': sha, 'ARGS_JSON': chain_args,
        'SIZE_NOTE': json.dumps({'runs': 0, 'source': 'probe: no measured run of this kind yet'}),
    }
    print(render_job(Path(args.template).read_text(), values), end='')
    return 0


# ---------------------------------------------------------------------------------------------------------------------

def cmd_causes_check(args):
    listed = {line.split('#')[0].strip() for line in Path(args.file).read_text().splitlines()} - {''}
    table = table_causes()
    for cause in sorted(listed - table):
        print(f'{args.file} lists {cause}, which the cause table does not')
    for cause in sorted(table - listed):
        print(f'the cause table lists {cause}, which {args.file} does not')
    return 1 if listed != table else 0


def build_parser():
    parser = argparse.ArgumentParser(prog='usage-cutoff-chain.py', description=__doc__.split('\n\n')[0],
                                     allow_abbrev=False)
    commands = parser.add_subparsers(dest='command', required=True, metavar='COMMAND')
    phase = argparse.ArgumentParser(add_help=False)
    phase.add_argument('--run', required=True, help='the gate run id that names the run')
    phase.add_argument('--role', required=True, choices=('implementer', 'tester'))
    phase.add_argument('--store', required=True, help='DIR or gs://BUCKET/PREFIX, whose last component is the role')
    phase.add_argument('--repo-bundle')
    phase.add_argument('--source-archive', action='append', metavar='COMMIT=URL#SHA256')
    phase.add_argument('--base', required=True)
    phase.add_argument('--head', required=True)
    phase.add_argument('--target', nargs='+', required=True, help='modules, or @FILE with one per line')
    phase.add_argument('--base-target', nargs='+', help='the base build\'s targets (default: --target)')
    phase.add_argument('--toolchain', required=True, metavar='URL')
    phase.add_argument('--sha256', required=True)
    phase.add_argument('--patch')
    phase.add_argument('--patch-id', help='the patch\'s key-callers commit or variant')
    phase.add_argument('--work', required=True)
    phase.add_argument('--abs', default='/scratch/chain/run', help='the run\'s one absolute build directory')
    phase.add_argument('--heartbeats', metavar='N|LIST')
    phase.add_argument('--whatran', metavar='FILE')
    phase.add_argument('--fork-hb', metavar='FORK-DIR', help='forkhb\'s values of the same fork commit and toolchain, '
                       'whose files with a median d not 0 count toward the 80 that --heartbeats compiles for')
    phase.add_argument('--heartbeats-cap', type=int, default=HB_MAX_MODULES, metavar='M',
                       help=f'the most modules the N form of --heartbeats compiles (default {HB_MAX_MODULES})')
    phase.add_argument('--round-keys', metavar='KEYS', help='the keys of the round being measured')
    for name, text in (('base', 'BASE cold with records; stores the checkpoint'),
                       ('fresh', 'HEAD cold, nothing kept (LAKE_USAGE_CUTOFF_KEEP=false)'),
                       ('seconds', 'the run\'s seconds table'),
                       ('arm', 'HEAD over the restored base with LAKE_USAGE_KEYS_OFF'),
                       ('overhead-before', 'HEAD cold with usage recorded, the release before\'s toolchain'),
                       ('overhead-head', 'HEAD cold with usage recorded, this head\'s toolchain'),
                       ('run', 'the listed phases in order, each skipped when stored')):
        sub = commands.add_parser(name, parents=[phase], help=text, allow_abbrev=False)
        sub.set_defaults(func=cmd_phase)
        if name == 'arm':
            sub.add_argument('--rules-off', default='', metavar='KEYS')
        if name == 'run':
            sub.add_argument('--phases', required=True,
                             help='comma-separated, in order: base,fresh,seconds,arm:,arm:simp,arm:simp+grind,...')
            sub.add_argument('--before-toolchain', metavar='URL#SHA256',
                             help='overhead-before\'s toolchain, the release before\'s, built in the same pod as '
                             'overhead-head')
    report = commands.add_parser('report', help='report.json from stored phases', allow_abbrev=False)
    report.add_argument('--work', nargs='+', required=True, help='local store roots or directories below them')
    report.add_argument('--out', default='report.json')
    report.add_argument('--plant-stale', action='store_true')
    report.add_argument('--heartbeats', action='append', metavar='RUN=VALUE')
    report.add_argument('--exceptions', metavar='FILE')
    report.add_argument('--pr-runs')
    report.add_argument('--push-runs')
    report.add_argument('--mq-runs')
    report.add_argument('--second-round', metavar='KEYS')
    report.add_argument('--read-whole', metavar='KEYS',
                        help='the keys the reading measures: `built` reads each on the chain of the arm with all of '
                             'them read whole, and any other key on the all-keys arm\'s')
    report.add_argument('--before-stand-in', metavar='TEXT',
                        help='the release that overhead-before\'s toolchain stands in for, named beside it')
    report.set_defaults(func=cmd_report)
    gate = commands.add_parser('gate-run', help='one gate run\'s path and reasons', allow_abbrev=False)
    gate.add_argument('--verdicts', required=True,
                      help='a usage-verdicts.jsonl or measure.py output file, or the run\'s buck2-gate-verdict artifact '
                      '(a directory or its zip); an artifact without usage-verdicts.jsonl is not read')
    gate.add_argument('--whatran', required=True)
    gate.add_argument('--repo-bundle')
    gate.add_argument('--source-archive', action='append', metavar='COMMIT=URL#SHA256')
    gate.add_argument('--head', required=True)
    gate.add_argument('--out', required=True)
    gate.add_argument('--compare', metavar='DECISIONS',
                      help='a harness arm\'s decision records, whose attempts the verdicts are compared with; the gate '
                      'lines\' keys stay as they are (see --closure-parts)')
    gate.add_argument('--closure-parts', metavar='DECISIONS',
                      help='Lake\'s decision records of the same run: each gate line with the cause '
                      f'`{GATE_CLOSURE[1]}`, which only the gate writes, takes the key of the closure part that '
                      'its module\'s last attempt there names (closure-order, closure-tables, closure-derived or '
                      'closure-both), as Lake\'s own line of that part maps; a module with no such attempt exits 2. '
                      'Other lines stay as they are')
    gate.add_argument('--work')
    gate.set_defaults(func=cmd_gate_run)
    causes = commands.add_parser('causes-check', help='the cause table against a usageKeys.causes file')
    causes.add_argument('file')
    causes.set_defaults(func=cmd_causes_check)
    agree = commands.add_parser('agree', help='one module\'s verdict in a stored arm against the step-1 replay\'s',
                                allow_abbrev=False)
    agree.add_argument('--replay', required=True, help='the step-1 analysis directory that holds replay.py')
    agree.add_argument('--module', required=True)
    agree.add_argument('--work', required=True, help='the stored phases of one run (its base, fresh and the arm)')
    agree.add_argument('--arm', default='arm-all')
    agree.add_argument('--rule', default='today', choices=('today', 'b1'),
                       help='the replay\'s rule set: today (no keys), b1 (Key 2\'s row)')
    agree.set_defaults(func=cmd_agree)
    fork = commands.add_parser('forkhb', help='c-heartbeats\' fork half: tests/elab files compiled without and with '
                               '--usage', allow_abbrev=False)
    fork.add_argument('--stage1', required=True, metavar='DIR',
                      help='a stage1 tree, which holds bin/lean: the lean of the build\'s '
                      'tests/with_stage1_test_env.sh')
    fork.add_argument('--tests', required=True, metavar='LIST',
                      help='tests/elab file names, comma-separated, or @FILE with one per line; every '
                      'heartbeatReport*.lean is added')
    fork.add_argument('--out', required=True, metavar='FORK-DIR',
                      help='DIR or gs://BUCKET/PREFIX that the values go to (heartbeats.json): hbcheck\'s FORK-DIR')
    fork.add_argument('--commit', metavar='SHA', help='the stage1 tree\'s fork commit, with --sha256')
    fork.add_argument('--sha256', metavar='HEX', help='the SHA-256 of the toolchain built from that commit')
    fork.add_argument('--forced-reservation-failure', action='store_true',
                      help='also compile the forced reservation failure\'s tests in each of its halves')
    fork.add_argument('--compile-heap-plant', action='store_true',
                      help='also compile the compile-heap plant\'s tests with LEAN_USAGE_HEAP_COMPILE_HEAP_TEST')
    fork.add_argument('--pre-fix-recorder', action='store_true',
                      help='also compile the pre-fix recorder arm (HB_FORCED_ENV pre_fix), every half over both lists')
    fork.set_defaults(func=cmd_forkhb)
    check = commands.add_parser('hbcheck', help='c-heartbeats over the fork half\'s values and a run\'s stored fresh '
                                'phase together', allow_abbrev=False)
    check.add_argument('fork', metavar='FORK-DIR', help='forkhb\'s --out, a DIR or gs:// prefix')
    check.add_argument('run', metavar='RUN-DIR', nargs='?',
                       help='a stored fresh phase of `run --heartbeats`, a DIR or gs:// prefix; without it, the fork '
                       'half alone')
    check.add_argument('--exceptions', metavar='FILE', help='as report\'s: {"heartbeats": [{module, command, '
                       'exception}]}')
    check.add_argument('--out', metavar='FILE', help='the check, as JSON')
    check.set_defaults(func=cmd_hbcheck)
    job = commands.add_parser('render-job', help='the Job of script/usage-cutoff-chain-job.yaml, with this script '
                              'staged under gs://theorem-build-io/in/', allow_abbrev=False)
    job.add_argument('--template', default=str(Path(__file__).resolve().parent / 'usage-cutoff-chain-job.yaml'))
    job.add_argument('--name', required=True, help='part of the Job\'s name: the run and what it runs')
    job.add_argument('--kind', required=True, choices=sorted(JOB_SIZES))
    job.add_argument('--session', required=True, help='the submitting agent session\'s id')
    job.add_argument('--session-title', required=True)
    job.add_argument('--cpu')
    job.add_argument('--memory')
    job.add_argument('--scratch')
    job.add_argument('--deadline', type=int)
    job.add_argument('--compute-class', choices=('spot', 'default'))
    job.add_argument('--no-stage', action='store_true', help='leave the script unstaged (it is staged already)')
    job.add_argument('args', nargs=argparse.REMAINDER, help='-- and the harness\'s own arguments in the Job')
    job.set_defaults(func=cmd_render_job)
    return parser


def main(argv=None):
    try:
        args = build_parser().parse_args(argv)
    except SystemExit as e:
        return e.code if isinstance(e.code, int) else 2
    try:
        return args.func(args)
    except Refusal as e:
        print(f'usage-cutoff-chain: {e}', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
