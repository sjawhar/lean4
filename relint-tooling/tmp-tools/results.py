import glob
import re
import sys

for d in sys.argv[1:]:
    print('==', d)
    try:
        print(open(f'{d}/result/summary.txt').read())
    except Exception as e:
        print('no summary:', e)
    for f in sorted(glob.glob(f'{d}/result/test-*.log')):
        for line in open(f, errors='replace'):
            if re.search(r'(SEAL|R24)-(RESULT|SUMMARY)', line):
                print('  ' + line.rstrip()[:400])
