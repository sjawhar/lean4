"""Create test-only v28 fixture inputs, without consulting the S3 sender."""
import argparse
import json
from pathlib import Path
import shutil

V28_FILES = ('usekey.part', 'usage.compact', 'usekey.views', 'reads.json')


def prepare(source, output, worker, toolchain):
    output.mkdir()
    shutil.copytree(source / 'w', output / 'w')
    for name, expected in [('actions.json', {'Leaf', 'Importer'}),
                           ('legacy-actions.json', {'Neutral.Leaf', 'Neutral.Importer'})]:
        fixture = json.loads((source / name).read_text())
        if fixture.get('usage', False) or set(fixture['actions']) != expected:
            raise ValueError(f'{name}: not the historical r25 fixture')
        fixture['usage'] = True
        fixture['platform']['toolchain'] = toolchain
        fixture['usekey_part_format'] = 6
        for module, action in fixture['actions'].items():
            relative = module.replace('.', '/')
            argv = action['argv']
            old_source = f'src/{relative}.lean'
            new_source = f'pkg-src/{relative}.lean'
            usage = f'lib/neutral/{relative}.usage'
            if argv[4:6] != ['/theorem/lean4-release-507b0038b9/bin/lean', old_source] or argv[-1] != '--json':
                raise ValueError(f'{name}:{module}: unexpected r25 argv')
            if f'w/{old_source}' not in action['files'] or len(action['digests']) != 3:
                raise ValueError(f'{name}:{module}: unexpected r25 inputs')
            alias = output / 'w' / new_source
            alias.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(output / 'w' / old_source, alias)
            action['files'] = sorted([*action['files'], f'w/{new_source}'])
            action['argv'] = [*argv[:4], worker, f'--usage={usage}', '--usekey=usekey.part',
                              '--usage-compact=usage.compact', '--usekey-views=usekey.views',
                              f'./{new_source}', *argv[6:], '--reads-handed', '--reads=reads.json']
            action['output_paths'] = sorted([*action['output_paths'], usage,
                                             f'lib/neutral/{relative}.resolved', *V28_FILES])
            del action['digests']
            action.pop('input_digests', None)
        (output / name).write_text(json.dumps(fixture, indent=2) + '\n')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('historical', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('--worker-lean', required=True)
    parser.add_argument('--toolchain', required=True)
    args = parser.parse_args()
    if not args.worker_lean.startswith('/') or not args.worker_lean.endswith('/bin/lean'):
        parser.error('--worker-lean must be the absolute worker compiler path')
    if len(args.toolchain) != 71 or not args.toolchain.startswith('sha256:') or any(
        char not in '0123456789abcdef' for char in args.toolchain[7:]
    ):
        parser.error('--toolchain must be sha256 followed by 64 lowercase hex digits')
    prepare(args.historical, args.output, args.worker_lean, args.toolchain)
