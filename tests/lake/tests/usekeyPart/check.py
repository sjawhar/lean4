#!/usr/bin/env python3
"""Checks `usekey.part` files (doc/dev/usekey-part.md, format 6) against the version-28 usage keys Lake wrote.

    check.py [--known=GLOB=REASON]... [--olean-sha-all] [--require=KIND,...] PARTS_DIR LEAN ROOT...

PARTS_DIR holds the parts that `lean --usekey` wrote, in format version 6 (`wrap-lean.sh` names them `<n>.part`), the
compact records that `lean --usage-compact` wrote beside them (`<n>.compact`), the importer views that
`lean --usekey-views` wrote (`<n>.views`, whose digest and sizes the part's header gives), and `<n>.args`. Each ROOT is searched for
the keys Lake wrote today (`.usekey` parts of `*.usepack` packs, wherever a pack is: build directories and artifact
caches) and for usage indexes (`usage-index/**/<name>.json` and `<name>.pre`). A key is matched with the parts whose
header names the same `.usage` and `.olean` digests. For each matched key:

  1. the key that joins the part with Lake's fields (`closure`, `local`, `log`, `input`, `modsys`, `pins`, which Lake
     derives from the header's `rows`, and each `extra` entry's `.olean` hash from the key; the header's `extra`
     entries of the modules the key's `extra` names, whose names and `moduleDigest`s must be the key's, in order; the
     views' heads, the private one with the header's `importedClosures`, and `views`, the views' digest and sizes)
     equals the key byte for byte;
  2. the same join without `input`, whose `Lake.Hash.ofString` names the compile's usage-index entry, equals the key
     without its `input`; that name is looked up among the usage-index entries found;
  3. for each compact record found (`<name>.pre`, `PrefilterUsage.encode` of the `.usage` as the usage index made it),
     the compact file of a part with the same `.usage` digest equals it; every part has a compact file, empty when the
     part is refused;
  4. the header's `oleanSha` is the SHA-256 (first 128 bits) of the `.olean` beside the key's pack, for at least one key.

Controls, which must fail the comparison they belong to: one changed byte in the importer head of a matched part,
one in a compact file, and the name of a join with one changed byte. The result is FAIL when a comparison fails, a
control passes, or a check compared nothing (UNKNOWN is printed for what could not be enumerated).
"""
import fnmatch
import hashlib
import json
import os
import subprocess
import sys
import tempfile


def scan_string(b, i):
    """The index after the JSON string starting at b[i] == '"'."""
    assert b[i:i + 1] == b'"'
    i += 1
    while True:
        c = b[i:i + 1]
        if c == b'\\':
            i += 2
        elif c == b'"':
            return i + 1
        elif c == b'':
            raise ValueError('unterminated string')
        else:
            i += 1


def scan_value(b, i):
    """The index after the JSON value starting at b[i] (compressed JSON: no whitespace)."""
    c = b[i:i + 1]
    if c == b'"':
        return scan_string(b, i)
    if c in (b'{', b'['):
        depth = 0
        while True:
            c = b[i:i + 1]
            if c == b'"':
                i = scan_string(b, i)
                continue
            if c in (b'{', b'['):
                depth += 1
            elif c in (b'}', b']'):
                depth -= 1
                if depth == 0:
                    return i + 1
            elif c == b'':
                raise ValueError('unterminated value')
            i += 1
    j = i
    while j < len(b) and b[j:j + 1] not in (b',', b']', b'}'):
        j += 1
    return j


def members(b):
    """The raw members of the compressed JSON object b, in order: [(key, raw value bytes)]."""
    assert b[:1] == b'{', b[:20]
    out, i = [], 1
    if b[1:2] == b'}':
        return out
    while True:
        j = scan_string(b, i)
        key = json.loads(b[i:j])
        assert b[j:j + 1] == b':'
        k = scan_value(b, j + 1)
        out.append((key, b[j + 1:k]))
        if b[k:k + 1] == b'}':
            assert k + 1 == len(b), 'bytes after the object'
            return out
        assert b[k:k + 1] == b','
        i = k + 1


def elements(b):
    """The raw elements of the compressed JSON array b."""
    assert b[:1] == b'['
    out, i = [], 1
    if b[1:2] == b']':
        return out
    while True:
        k = scan_value(b, i)
        out.append(b[i:k])
        if b[k:k + 1] == b']':
            return out
        assert b[k:k + 1] == b','
        i = k + 1


def read_pack_key(path):
    """The `.usekey` bytes of the pack at path (format 3, `doc/dev/usepack.md`, or 2 or 1: the key is held, first), or None:
    also when the pack's header does not give the bytes' digest (Lake reads such a pack as no records; some tests write
    one on purpose)."""
    with open(path, 'rb') as f:
        head = f.read(512)
        nl = head.find(b'\n')
        # formats 1 and 2 name the key the same way
        if not any(head.startswith(b'lake-usepack %d ' % v) for v in (3, 2, 1)) or nl < 0:
            return None
        fields = head[:nl].split(b' ')[2:]
        k = fields[0]
        if not k.startswith(b'k=') or k == b'k=-':
            return None
        size, digest = k[2:].split(b':')
        f.seek(nl + 1)
        key = f.read(int(size))
        if hashlib.sha256(key).hexdigest()[:32].encode() != digest:
            return None
        return key


# A part's header without its `rows` holds no closure-sized field: `extra` and `importedClosures` list the modules the
# compile used beyond its closure and its direct imports, a few at most in these trees.
HEADER_BOUND = 4096


def head_with_closures(head, closures):
    """The raw object `head` (an importer head, compressed JSON) with the member `importedClosures` (raw `closures`)
    after `closure`, as the key's `importer` holds it (keys in byte order)."""
    items = members(head)
    out = []
    for k, v in items:
        out.append(json.dumps(k).encode() + b':' + v)
        if k == 'closure':
            out.append(b'"importedClosures":' + closures)
    return b'{' + b','.join(out) + b'}'


def parse_part(path):
    """A part of format version 6 at path, with the compact record beside it (`<n>.compact`; None if there is none)
    and its importer views (`<n>.views`, whose SHA-256 and sizes the header gives): its header holds no closure row, no
    pins and no view (`rows`, one hex digit per closure module, the digests of the rows with data, and the views' heads
    instead), and, but for `rows`, a size that does not grow with the closure (at most HEADER_BOUND)."""
    with open(path, 'rb') as f:
        b = f.read()
    nl = b.index(b'\n')
    h = b[:nl]
    hdr = json.loads(h)
    rest = b[nl + 1:]
    size_e = hdr['importerE'] or 0
    views_path = path[:-len('.part')] + '.views'
    if not os.path.isfile(views_path):
        raise ValueError(f'{path}: no views file {views_path}')
    with open(views_path, 'rb') as f:
        views = f.read()
    if (hdr.get('version') != 6 or 'compact' in hdr or 'modsys' in hdr or 'modsysAll' in hdr or rest or
            len(views) != hdr['importer'] + size_e or len(hdr['oleanSha']) != 32):
        raise ValueError(f'{path}: not a part of version 6 with the sizes its header gives')
    if hashlib.sha256(views).hexdigest()[:32] != hdr['views']:
        raise ValueError(f'{path}: its views file does not have the digest its header gives')
    if (hdr['importerEHead'] is None) != (hdr['importerE'] is None):
        raise ValueError(f'{path}: it has an exported view without its head, or a head without the view')
    if 'closureFlat' in hdr or 'pins' in hdr:
        raise ValueError(f'{path}: its header holds closure rows or pins')
    rows = hdr.get('rows')
    if (not isinstance(rows, str) or any(c not in '0123456789abcdef' for c in rows)
            or not isinstance(hdr.get('rowsExact'), bool)
            or any(not isinstance(hdr.get(k), str) or len(hdr[k]) != 32 for k in ('rowsData', 'rowsDataModules'))):
        raise ValueError(f'{path}: its header has no rows of hex digits, row digests or rowsExact')
    if len(h) - len(rows) > HEADER_BOUND:
        raise ValueError(f'{path}: its header without rows is {len(h) - len(rows)} bytes, over {HEADER_BOUND}')
    compact_path = path[:-len('.part')] + '.compact'
    compact = None
    if os.path.isfile(compact_path):
        with open(compact_path, 'rb') as f:
            compact = f.read()
    raw = dict(members(h))
    return {'path': path, 'raw': raw, 'hdr': hdr, 'views': views,
            'importer': head_with_closures(raw['importerHead'], raw['importedClosures']),
            'importerE': raw['importerEHead'] if hdr['importerEHead'] is not None else None, 'compact': compact}


def join(key_members, part, with_input=True, importer=None):
    """The version-28 key Lake writes from `part` and Lake's fields (`closure`, `local`, `log`, `input`, `modsys`, the
    `.olean` hash of each `extra` entry) of the key whose raw members are `key_members`: `importerE` when the part has
    an exported view, `server` and `private` when the part has them (a `module` file). The `extra` entries are the
    part's, for the modules the key's `extra` names; each takes the key's element when its name and `moduleDigest` are
    the part's, and a value no key holds when they are not."""
    km = dict(key_members)
    raw = part['raw']
    hdr = part['hdr']
    key_elements = elements(km['extra'])
    key_extra = json.loads(km['extra'])
    names = {json.dumps(v[0]) for v in key_extra}
    extra = []
    for e in hdr['extra']:
        if json.dumps(e[0]) not in names:
            continue
        i = len(extra)
        same = i < len(key_extra) and key_extra[i][0] == e[0] and key_extra[i][2] == e[1]
        extra.append(key_elements[i] if same else b'"not the part\'s"')
    out = b'{"closure":' + km['closure'] + b',"extra":[' + b','.join(extra) + b'],"flat":' + raw['flat']
    out += b',"importer":' + (part['importer'] if importer is None else importer)
    if part['importerE'] is not None:
        out += b',"importerE":' + part['importerE']
    if with_input and 'input' in km:
        out += b',"input":' + km['input']
    out += b',"local":' + km['local'] + b',"log":' + km['log']
    out += b',"modsys":' + km['modsys'] + b',"olean":' + raw['olean'] + b',"pins":' + km['pins']
    if hdr['private'] is not None:
        out += b',"private":' + raw['private']
    if hdr['server'] is not None:
        out += b',"server":' + raw['server']
    out += b',"usage":' + raw['usage'] + b',"version":28'
    out += b',"views":{"digest":' + raw['views'] + b',"importer":' + raw['importer'] + b',"importerE":' + raw['importerE']
    return out + b'}}'


def without_input(key_members):
    return b'{' + b','.join(json.dumps(k).encode() + b':' + v for k, v in key_members if k != 'input') + b'}'


def first_diff(a, b):
    n = min(len(a), len(b))
    i = next((i for i in range(n) if a[i] != b[i]), n)
    return f'first difference at byte {i}: key {a[max(0, i - 60):i + 60]!r} / join {b[max(0, i - 60):i + 60]!r}'


def flip(b, at):
    """b with the hex digit or byte at `at` changed."""
    c = b[at:at + 1]
    r = b'1' if c == b'0' else b'0' if c.isalnum() else bytes([b[at] ^ 1])
    return b[:at] + r + b[at + 1:]


def main():
    # --known=GLOB=REASON: a key whose pack path matches GLOB and that no part joins to is listed with REASON instead of
    # failing the check (a suite that plants a key by hand, or rewrites a module's imports while it compiles)
    known_globs = [a[len('--known='):].split('=', 1) for a in sys.argv[1:] if a.startswith('--known=')]
    # --olean-sha-all: every matched key with an `.olean` beside its pack must confirm `oleanSha` (a tree no suite edits)
    sha_all = '--olean-sha-all' in sys.argv[1:]
    # --require=KIND[,KIND]: at least one key of each kind must equal its join (`module`: a `module` file's key, with
    # `server`; `flat-importer`: a non-`module` file's key with `flat` true, a plain importer of a `module` file;
    # `exported`: a key with `importerE`; `plain`: a key with `flat` false)
    required = [k for a in sys.argv[1:] if a.startswith('--require=') for k in a[len('--require='):].split(',') if k]
    args = [a for a in sys.argv[1:]
            if not a.startswith('--known=') and not a.startswith('--require=') and a != '--olean-sha-all']
    parts_dir, lean, roots = args[0], args[1], args[2:]
    fails, notes, known = [], [], []
    parts, bad_parts = [], 0
    for name in sorted(os.listdir(parts_dir)):
        if name.endswith('.part'):
            try:
                parts.append(parse_part(os.path.join(parts_dir, name)))
            except (ValueError, KeyError, json.JSONDecodeError) as e:
                bad_parts += 1
                fails.append(f'unreadable part {name}: {e}')
    by_digests = {}
    by_usage = {}
    for p in parts:
        by_digests.setdefault((p['hdr']['usage'], p['hdr']['olean']), []).append(p)
        if p['compact'] is None:
            fails.append(f'{p["path"]}: no compact record beside it')
        elif p['hdr']['refused'] is not None:
            if p['compact'] or p['views']:
                fails.append(f'{p["path"]}: refused, but its importer views or compact record is not empty')
        else:
            by_usage.setdefault(p['hdr']['usage'], []).append(p)
    keys, index_names, pres = {}, set(), []
    for root in roots:
        for d, dirs, files in os.walk(root):
            in_index = os.sep + 'usage-index' + os.sep in d + os.sep
            for f in files:
                path = os.path.join(d, f)
                if os.path.islink(path) or not os.path.isfile(path):
                    continue
                if in_index and f.endswith('.json'):
                    index_names.add(f[:-5])
                elif in_index and f.endswith('.pre'):
                    pres.append(path)
                elif f.endswith('.usepack') or '/artifacts' in d:
                    try:
                        key = read_pack_key(path)
                    except (OSError, ValueError):
                        key = None
                    if key is not None:
                        keys.setdefault(key, path)
    print(f'parts {len(parts)} (unreadable {bad_parts}, refused {sum(p["hdr"]["refused"] is not None for p in parts)})')
    print(f'keys {len(keys)}, usage-index entries {len(index_names)}, compact records {len(pres)}')
    if not keys:
        print('UNKNOWN: no usage key found under ' + ' '.join(roots))
        fails.append('no keys')
    matched, equal, no_part = [], 0, 0
    other = 0
    for key, where in keys.items():
        try:
            km = members(key)
            kd = dict(km)
            assert json.loads(kd['version']) == 28 and all(
                f in kd for f in ('closure', 'extra', 'flat', 'importer', 'local', 'log', 'pins', 'views'))
            digests = (json.loads(kd['usage']), json.loads(kd['olean']))
        except (AssertionError, ValueError, KeyError, IndexError):
            # not a key of this format (a test's fixture of another version, or one it wrote by hand)
            other += 1
            continue
        cand = by_digests.get(digests, [])
        if not cand:
            no_part += 1
            print(f'no part: {where} (no part has its .usage and .olean digests)')
            continue
        good = [p for p in cand if join(km, p) == key]
        if good:
            equal += 1
            matched.append((key, km, good[0], where))
            if not all(join(km, p) == key for p in cand):
                notes.append(f'{where}: {len(cand) - len(good)} of {len(cand)} parts with its digests join differently')
        else:
            reason = next((r for g, r in known_globs if fnmatch.fnmatch(where, g)), None)
            msg = (f'{where}: no part joins to its key ({len(cand)} with its digests; {cand[0]["path"]}): '
                   + first_diff(key, join(km, cand[0])))
            if reason is None:
                fails.append(msg)
            else:
                known.append(f'{reason}: {msg}')
    for g, r in known_globs:
        if not any(k.startswith(f'{r}: ') and fnmatch.fnmatch(k[len(r) + 2:].split(':', 1)[0], g) for k in known):
            notes.append(f'--known {g} ({r}) matched no key that differs')
    for k in known:
        print('known difference:', k)
    print(f'keys equal to a join {equal} of {len(keys) - no_part - other} with a part; {no_part} keys have no part; '
          f'{other} are not keys of version 28')
    if len(keys) - no_part - other == 0:
        fails.append('no key has a part: nothing compared')
    kinds = {'module': 0, 'flat-importer': 0, 'exported': 0, 'plain': 0}
    for _, km, _, _ in matched:
        kd = dict(km)
        flat = kd['flat'] == b'true'
        kinds['module'] += 'server' in kd
        kinds['flat-importer'] += flat and 'server' not in kd
        kinds['exported'] += 'importerE' in kd
        kinds['plain'] += not flat
    print('equal keys by kind: ' + ', '.join(f'{k} {n}' for k, n in kinds.items()))
    for k in required:
        if kinds.get(k, 0) == 0:
            fails.append(f'--require: no key of kind {k} equals its join')
    # index names: Lake.Hash.ofString of each join without input, by the toolchain's own Lake
    named = 0
    control_name = None
    if matched:
        lines = []
        for key, km, p, _ in matched:
            nk = without_input(km)
            nj = join(km, p, with_input=False)
            if nk != nj:
                fails.append(f'{p["path"]}: the join without input differs from the key without input: '
                             + first_diff(nk, nj))
            lines.append(nj)
        key0, km0, p0, _ = matched[0]
        imp = p0['importer']
        at = imp.index(b'"closure":"') + len(b'"closure":"')
        control_name = join(km0, p0, with_input=False, importer=flip(imp, at))
        with tempfile.TemporaryDirectory() as t:
            src, lst = os.path.join(t, 'hash.lean'), os.path.join(t, 'joins.txt')
            with open(src, 'w') as f:
                f.write('import Lake.Build.Trace\n'
                        'def main (args : List String) : IO Unit := do\n'
                        '  for l in (← IO.FS.lines args[0]!) do IO.println (Lake.Hash.ofString l).hex\n')
            with open(lst, 'wb') as f:
                f.write(b'\n'.join(lines + [control_name]) + b'\n')
            r = subprocess.run([lean, '--run', src, lst], capture_output=True, text=True)
            if r.returncode != 0:
                fails.append(f'hash.lean failed: {r.stderr[-2000:]}')
                hashes = []
            else:
                hashes = r.stdout.split()
        if len(hashes) == len(lines) + 1:
            named = sum(h in index_names for h in hashes[:-1])
            if hashes[-1] in index_names:
                fails.append('control: a join with a changed byte names a usage-index entry')
        elif not any(x.startswith('hash.lean') for x in fails):
            fails.append(f'hash.lean printed {len(hashes)} names for {len(lines) + 1} joins')
        # control: a changed importer byte fails the join
        if join(km0, p0, importer=flip(imp, at)) == key0:
            fails.append('control: a part with a changed importer byte still joins to the key')
    print(f'usage-index entries named by a join: {named}')
    if matched and named == 0:
        fails.append('no join names a usage-index entry: index names not compared')
    # compact records
    compared, same = 0, 0
    control_done = False
    for pre in pres:
        with open(pre, 'rb') as f:
            b = f.read()
        if b[:5] != b'LKUP\x02' or len(b) < 21:
            continue
        hi, lo = int.from_bytes(b[5:13], 'little'), int.from_bytes(b[13:21], 'little')
        cand = by_usage.get(f'{hi:016x}{lo:016x}', [])
        if not cand:
            continue
        compared += 1
        if any(p['compact'] == b for p in cand):
            same += 1
        else:
            fails.append(f'{pre}: no part with its .usage digest has its bytes ({cand[0]["path"]}): '
                         + first_diff(b, cand[0]['compact']))
        if not control_done:
            control_done = True
            c = cand[0]['compact']
            if c and flip(c, len(c) - 1) == b:
                fails.append('control: a compact file with a changed byte still equals the record')
    print(f'compact records compared {compared}, equal {same}')
    # oleanSha: Digest.ofBytes (the first 128 bits of SHA-256) of the `.olean` the compile wrote, compared with the
    # `.olean` beside each matched key's pack in a build directory (a later build or a suite can rewrite that file, so a
    # difference is listed, and the check fails only when no key confirms it)
    sha_same, sha_differ = 0, []
    for key, km, p, where in matched:
        if not where.endswith('.usepack') or '/artifacts' in where:
            continue
        olean = where[:-len('usepack')] + 'olean'
        if not os.path.isfile(olean):
            continue
        with open(olean, 'rb') as f:
            sha = hashlib.sha256(f.read()).hexdigest()[:32]
        if sha == p['hdr']['oleanSha']:
            sha_same += 1
            if sha_same == 1 and flip(sha.encode(), 0).decode() == p['hdr']['oleanSha']:
                fails.append('control: an oleanSha with a changed digit still equals the .olean\'s SHA-256')
        else:
            sha_differ.append(olean)
    print(f'oleanSha equal to the SHA-256 of the .olean beside its key: {sha_same}; differ: {len(sha_differ)}')
    for o in sha_differ[:10]:
        print('note: oleanSha differs from', o)
    if matched and sha_same == 0:
        fails.append('no oleanSha equals the SHA-256 of the .olean beside its key: oleanSha not confirmed')
    if sha_all and sha_differ:
        fails.append(f'--olean-sha-all: {len(sha_differ)} keys have an oleanSha other than the .olean beside them')
    if compared == 0:
        fails.append('no compact record has a part: compact records not compared')
    for n in notes[:20]:
        print('note:', n)
    for x in fails[:50]:
        print('FAIL:', x)
    print('RESULT', 'FAIL' if fails else 'PASS')
    sys.exit(1 if fails else 0)


if __name__ == '__main__':
    main()
