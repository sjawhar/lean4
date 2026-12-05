#!/usr/bin/env bash
# LINUX-2676 W-0: Review direct C/C++ string byte access sites, including inline calls.
python3 - "${FILE:-${BASH_SOURCE[0]}}" <<'PY'
from pathlib import Path
import re
import sys

script = Path(sys.argv[1]).resolve()
root = script.parents[2]
source = root / 'src'
rows = []
for row in script.with_name('source_watch_sites.tsv').read_text().splitlines():
    if not row or row.startswith('#'):
        continue
    path, classification, reason, pattern = row.split('\t')
    assert classification in {'range', 'whole', 'address', 'not-input', 'unnoted'}, row
    assert reason, row
    rows.append((path, classification, reason, re.compile(pattern)))

access = re.compile(r'\b(?:lean_string_cstr(?:_raw)?|string_cstr|lean_string_data)\s*\(|\bm_data\b')
# ShareCommon also reads string storage as part of an untyped object body.
body_read = re.compile(r'\b(?:memcmp|hash_str)\(.*reinterpret_cast<.*header_sz')
# These are typed array, scalar array, external or internal workspace fields, not strings.
not_string = re.compile(r'\b(?:lean_to_array|lean_to_sarray|lean_to_external)\([^)]*\)->m_data')
paths = [source / 'include/lean/lean.h']
for tree in ('runtime', 'library'):
    paths.extend(p for p in (source / tree).rglob('*') if p.suffix in {'.c', '.cc', '.cpp', '.h', '.hpp'})
failed = False
matched = 0
for path in sorted(paths):
    rel = path.relative_to(source).as_posix()
    for number, line in enumerate(path.read_text().splitlines(), 1):
        code = line.strip()
        reads_body = rel == 'runtime/sharecommon.cpp' and body_read.search(code)
        if not (access.search(code) or reads_body) or code.startswith(('//', '*', '/*')):
            continue
        if 'm_data' in code and not_string.search(code) and not re.search(r'\blean_to_string\(', code):
            continue
        entries = [(kind, reason) for target, kind, reason, pat in rows if rel == target and pat.fullmatch(code)]
        if len(entries) != 1:
            failed = True
            print(f'W-0 UNCLASSIFIED {rel}:{number}: {code} (matches: {len(entries)})', file=sys.stderr)
        else:
            kind, reason = entries[0]
            matched += 1
            print(f'W-0 {rel}:{number}: {kind}: {reason}: {code}')
assert matched, 'W-0 invalid inventory: no sites matched'
sys.exit(failed)
PY
