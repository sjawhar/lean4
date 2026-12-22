import hashlib
import json
import re
import shutil
import sys
from pathlib import Path

source, root, out = map(Path, sys.argv[1:])
bind = source / 'P.usebind'
raw = bind.read_bytes()
data = json.loads(raw)
assert data['version'] == 28, ('paired writer did not emit v28', data['version'])
assert not (source / 'P.usekey').exists(), 'fixture unexpectedly emitted a reusable key'
pattern = rb'("version"\s*:\s*)28\b'
assert len(re.findall(pattern, raw)) == 1, 'cannot isolate the version field'
wrong = re.sub(pattern, rb'\g<1>29', raw)
check = json.loads(wrong)
assert check['version'] == 29
check['version'] = 28
assert check == data
assert sum(a != b for a, b in zip(raw, wrong, strict=True)) == 1
for kind in ('valid', 'wrong', 'missing'):
    directory = root / kind
    directory.mkdir(parents=True)
    for path in source.glob('P.*'):
        if path.is_file() and path != bind:
            shutil.copyfile(path, directory / path.name)
    if kind != 'missing':
        (directory / bind.name).write_bytes(raw if kind == 'valid' else wrong)
record = {
    'sourceVersion': data['version'], 'changedVersion': 29,
    'validSHA256': hashlib.sha256(raw).hexdigest(), 'wrongSHA256': hashlib.sha256(wrong).hexdigest(),
    'oleanSHA256': hashlib.sha256((source / 'P.olean').read_bytes()).hexdigest(),
    'fields': sorted(data),
}
(out / 'usebind-inputs.json').write_text(json.dumps(record, sort_keys=True) + '\n')
print(json.dumps(record, sort_keys=True))
